#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/manage/rebind.sh — 멈춘 피처 하나의 런타임 결속을, 이 명령을 실행한 버전으로 승인받아 옮긴다. 있는 결속을 바꾸는 코드는 여기뿐이다
# scripts/feature-skill.sh 만 source 한다(lib/binding.sh, manage/store.sh·select.sh·project.sh·migrate.sh 뒤에). 정의와 상수뿐이다.
#   조회(preview)   결속·대상 버전, 상태 지문, 재결속 id, 호환 판정, 보류 사유, 다음 단계. 권위 파일·승인·저널·결속을 쓰지 않는다
#   적용(apply)     <원본>/.claude/ALLOW_RUNTIME_REBIND 에 그 id 가 있을 때만. 피처의 러너 잠금을 쥔 채 저널의 단계를 차례로 끝낸다
# 저널: <worktree>/.agent-work/runtime-rebind/<id>/journal.json. 단계마다 한 일을 끝낸 뒤에 적고, 다시 실행하면 처음 끝나지 않은 단계부터 잇는다. 스스로 되돌리지 않는다.
#   저널은 잠금보다 먼저 만든다 — 그래야 잠금을 만든 직후에 죽어도 pid 없는 잠금이 누구 것인지 남는다. 마지막 단계(LOCK_RELEASED)의 기록이 완료다.
#   잠금에는 pid 를 쓰지 않는다 — 어느 버전의 러너도 pid 없는 잠금을 회수하지 않으므로, 중단된 사이에 결속을 이미 확인한 옛 러너가 들어오지 못한다.
# 옛 러너의 식별(명령줄에 feature-run.sh, 현재 디렉터리가 그 worktree)은 macOS 에서만 관찰했다. 다른 운영체제는 미확인이다. ps 나 디렉터리 조회가 실패하면 남아 있는 것으로 본다.
# 반환(적용): 0 끝났다 / 2 보류(까닭을 없앤 뒤 같은 명령으로 잇는다) / 1 거부(결속을 바꾸지 않았다)
# =============================================================
REBIND_TOKEN=".claude/ALLOW_RUNTIME_REBIND"
REBIND_FEATURE=""; REBIND_ORIGIN=""; REBIND_TREE=""
REBIND_WORK=""      # 그 worktree 의 WORK_DIR(절대 경로)
REBIND_JOURNAL=""
REBIND_TMP=""
REBIND_DETAIL=""

_rebind_command() { # [인자...] → stdout: 이 버전으로 같은 피처에 다시 실행할 재결속 명령
  printf 'cd %q && bash %q rebind --feature %q' "$REBIND_ORIGIN" "$FEATURE_SKILL_DIR/scripts/feature-skill.sh" "$REBIND_FEATURE"
  [ "$#" = 0 ] || printf ' %s' "$@"
}

_rebind_refuse() { echo "[FAIL] RUNTIME_REBIND_REFUSED: $1" >&2; return 1; }

_rebind_hold() { # 까닭 — 보류
  echo "[HOLD] RUNTIME_REBIND_HELD: $1" >&2
  echo "       이어가기: $(_rebind_command --apply)" >&2
  return 2
}

# ---------- 대상 확정 ----------
_rebind_locate() { # feature-id → REBIND_*·BINDING_JSON·WORK_DIR. 재결속할 수 없는 배치·위치면 1(또는 버전 선택의 실패로 exit 1)
  local config id
  REBIND_FEATURE="$1"
  [ "$FEATURE_LAYOUT" = shared ] && [ "$STORE_HOME/versions/$(binding_runtime_id)" -ef "$FEATURE_SKILL_DIR" ] \
    || { _rebind_refuse "대상은 이 명령을 실행한 버전인데 $FEATURE_SKILL_DIR 은 $STORE_HOME 에 설치된 버전이 아니다"; return; }
  select_runtime --feature "$1"
  [ "$SELECT_LAYOUT" = shared ] || { _rebind_refuse "프로젝트 사본(embedded)에는 런타임 결속이 없다 — 재결속 대상이 아니다: $SELECT_DIR"; return; }
  [ -n "$BINDING_JSON" ] || { _rebind_refuse "피처 $1 의 런타임 결속(.agent-work/runtime.json)이 없다 — 시작하지 않았거나 이미 정리된 피처다"; return; }
  REBIND_ORIGIN="$(cd "$(jq -r .origin_root <<< "$BINDING_JSON")" 2>/dev/null && pwd -P)" && [ "$REBIND_ORIGIN" = "$(_feature_paths_top "${FEATURE_PROJECT_ROOT:-.}")" ] \
    || { _rebind_refuse "원본 체크아웃에서 실행한다: $(jq -r .origin_root <<< "$BINDING_JSON")"; return; }
  REBIND_TREE="$(cd "$(feature_worktree_path "$1" "$(feature_main_root)")" 2>/dev/null && pwd -P)" || { _rebind_refuse "피처 $1 의 worktree 를 열 수 없다"; return; }
  config="$(_project_config "$REBIND_ORIGIN")"
  WORK_DIR="$(_select_work_dir "$config" "$REBIND_ORIGIN")" || { _rebind_refuse "프로젝트 설정에서 WORK_DIR 을 평가하지 못했다(위 오류 참고): $config"; return; }
  case "$WORK_DIR" in /*) REBIND_WORK="$WORK_DIR" ;; *) REBIND_WORK="$REBIND_TREE/$WORK_DIR" ;; esac
  id="$(_feature_paths_recorded "$REBIND_WORK/feature.json" feature)" && [ "$id" = "$1" ] || { _rebind_refuse "$REBIND_WORK/feature.json 이 피처 $1 의 기록이 아니다"; return; }
  release_verify "$FEATURE_SKILL_DIR" || { _rebind_refuse "RUNTIME_VERSION_INVALID: $RELEASE_DETAIL (대상 $FEATURE_SKILL_DIR)"; return; }
}

# ---------- 보류 사유 ----------
_rebind_lock_hold() { # → stdout: 러너 잠금이 막으면 한 줄. 죽은 pid 의 잠금은 막지 않는다
  local lock="$REBIND_WORK/.runner.lock" pid=""
  [ -e "$lock" ] || [ -L "$lock" ] || return 0
  { IFS= read -r pid < "$lock/pid"; } 2>/dev/null
  case "$pid" in
    ''|*[!0-9]*) echo "러너 잠금에 소유자가 없다(시작 중일 수 있다): $lock — 그 러너가 끝나기를 기다린다. 확실히 죽은 러너의 것이면 사용자가 정리한다" ;;
    *) ! kill -0 "$pid" 2>/dev/null || echo "러너가 실행 중이다(pid $pid) — 끝나거나 멈출 때까지 기다린다" ;;
  esac
}

_rebind_work_holds() { # → stdout: 끝나지 않은 작업마다 한 줄(까닭 — 공식 해결 절차). 읽을 수 없는 기록은 막는 쪽으로 본다
  local file state rc=0 run
  run="$(printf 'cd %q && feature-skill run --feature %q' "$REBIND_ORIGIN" "$REBIND_FEATURE")"
  file="$REBIND_WORK/native-agent/pending.json"
  if [ -e "$file" ] || [ -L "$file" ]; then
    state="$(jq -r .request_id "$file" 2>/dev/null)"
    echo "수용하지 않은 native 요청이 있다(${state:-읽을 수 없음}) — 결과를 받은 뒤 $run 으로 수용한다. 미전송 또는 종료가 확인된 요청만 사용자 결정 뒤 $(printf 'cd %q && feature-skill exec native-agent-bridge.sh discard %q' "$REBIND_TREE" "$state")"
  fi
  # discard removes pending, not the possibility of an in-flight Agent. Use
  # the same terminal evidence as recovery, scoped to this feature/worktree.
  state="$(cd "$REBIND_TREE" && source "$FEATURE_SKILL_DIR/scripts/lib/contract/chain-recovery.sh" &&
    chain_recovery_native_unfinished "$REBIND_WORK" "$REBIND_FEATURE")" || state="native 요청 종료 여부를 읽을 수 없다: $REBIND_WORK/native-agent"
  [ -z "$state" ] || printf '%s\n' "$state"
  for file in "$REBIND_WORK"/.session-*.codex-turn.json; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    state="$(jq -r '.state // ""' "$file" 2>/dev/null)"
    case "$state" in
      PREPARED|THREAD_READY|FAILED_BEFORE_SEND|CONSUMED|ACCEPTED|TURN_FAILED|REJECTED|DISCARDED_BY_USER) ;;
      *) echo "결과가 확정되지 않은 Codex 호출이 있다(상태 ${state:-읽을 수 없음}): $file — $(printf 'cd %q && feature-skill exec codex-app-server.sh reconcile %q' "$REBIND_TREE" "$(jq -r '.key // ""' "$file" 2>/dev/null)")" ;;
    esac
  done
  for file in "$REBIND_WORK"/.session-*.resume-pending.json; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    echo "수용이 확인되지 않은 codex 재개 호출이 있다: $file — $run 이 알리는 확인 절차를 먼저 끝낸다"
  done
  for file in "$REBIND_WORK"/contract-change/{txn,hold,restore}.json; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    echo "끝나지 않은 계약 변경 기록이 있다: $file — $run 이 기록대로 마저 끝낸다"
  done
  state="$(cd "$REBIND_TREE" && source "$FEATURE_SKILL_DIR/scripts/lib/contract/chain-recovery.sh" && chain_recovery_supersede_open)" || rc=$?
  [ "$rc" = 1 ] || echo "끝나지 않은 복구 세대 교체가 있다: $REBIND_WORK/recovery/supersede/$state — $run 이 같은 기록으로 마저 끝낸다"
}

# ---------- 호환 판정 ----------
_rebind_unsupported() { # rebind-id → stdout: 이 버전이 읽지 못하는 기록마다 "<기록>: <까닭>". 비어 있으면 호환이다. 판정은 이 버전의 러너가 한다
  local out rc=0
  out="$(cd "$REBIND_ORIGIN" && FEATURE_REBIND_CHECK="$1" bash "$FEATURE_SKILL_DIR/scripts/feature-run.sh" --feature "$REBIND_FEATURE" --contract-impact --json 2> "$REBIND_TMP/check.log" </dev/null)" || rc=$?
  if [ "$rc" = 0 ] && jq -es 'length == 1 and (.[0].rebind_check | type == "object" and (.unsupported | type) == "array" and .compatible == (.unsupported == []))' <<< "$out" >/dev/null 2>&1; then
    jq -r '.rebind_check.unsupported[] | "\(.record): \(.reason)"' <<< "$out"
  else
    echo "feature-run.sh --feature $REBIND_FEATURE --contract-impact --json: 호환 검사가 판정을 내지 못했다(종료 코드 $rc): $(tail -3 "$REBIND_TMP/check.log" | paste -sd' ' -)"
  fi
}

# ---------- 저널 ----------
_rebind_done() { jq -e --arg s "$1" '.steps | index($s) != null' "$REBIND_JOURNAL" >/dev/null 2>&1; } # step

_rebind_write() { # jq-식 [jq 인자...] — 저널을 한 번의 rename 으로 바꾼다
  local filter="$1"; shift
  jq "$@" "$filter" "$REBIND_JOURNAL" > "$REBIND_JOURNAL.tmp" && mv -f "$REBIND_JOURNAL.tmp" "$REBIND_JOURNAL"
}

_rebind_record() { # step [jq-식] [jq 인자...] — 끝낸 단계를 적는다
  local step="$1" filter="${2:-.}"; shift; [ "$#" = 0 ] || shift
  _rebind_write "$filter | .steps += [\$step]" --arg step "$step" "$@" || { _rebind_hold "저널을 쓰지 못했다: $REBIND_JOURNAL"; return; }
  _store_step "rebind-$step"
}

_rebind_open() { # rebind-id — 잠금보다 먼저 만드는 저널
  local dir="$REBIND_TREE/$BINDING_REBIND_ROOT/$1"
  REBIND_JOURNAL="$dir/journal.json"
  mkdir -p "$dir" && jq -n --arg id "$1" --arg feature "$REBIND_FEATURE" --arg tree "$REBIND_TREE" --arg lock "$REBIND_WORK/.runner.lock" --argjson bound "$BINDING_JSON" \
      --arg runtime "$(binding_runtime_id)" --arg commit "$(jq -r .commit "$FEATURE_SKILL_DIR/release-manifest.json")" --arg sha "$(_runtime_artifact_sha256 "$FEATURE_SKILL_DIR/release-manifest.json")" \
      --arg pid "$$" --arg start "$(_store_process_start "$$")" --arg now "$(date '+%FT%T%z')" \
      '{version: 1, rebind_id: $id, feature: $feature, worktree: $tree, owner: {pid: $pid, start: $start}, runner_lock: {path: $lock, owner: "rebind"}, started_at: $now, bound: $bound,
        target: ($bound + {runtime_id: $runtime, commit: $commit, manifest_sha256: $sha, created_at: $now}), files: null, steps: []}' > "$REBIND_JOURNAL.tmp" \
    && mv "$REBIND_JOURNAL.tmp" "$REBIND_JOURNAL"
}

_rebind_owner_alive() { # → 0 이면 저널의 소유 프로세스가 다른 프로세스로 살아 있다
  local pid start
  { IFS= read -r pid; IFS= read -r start; } < <(jq -r '.owner.pid // "", .owner.start // ""' "$REBIND_JOURNAL" 2>/dev/null)
  [ -n "${pid:-}" ] && [ "$pid" != "$$" ] && [ -n "${start:-}" ] && [ "$(_store_process_start "$pid")" = "$start" ]
}

_rebind_files_same() { # → 0 이면 결속을 뺀 권위 파일의 목록과 해시가 저널에 적은 것과 같다. 아니면 1(REBIND_DETAIL)
  local listed now others='$1 != ".agent-work/runtime.json"'
  listed="$(jq -r '.files[] | "\(.path)\t\(.sha256)"' "$REBIND_JOURNAL")" && now="$(_binding_authority_files "$REBIND_TREE")" \
    || { REBIND_DETAIL="권위 파일을 읽지 못했다: $REBIND_WORK"; return 1; }
  listed="$(awk -F'\t' "$others" <<< "$listed" | LC_ALL=C sort)"; now="$(awk -F'\t' "$others" <<< "$now" | LC_ALL=C sort)"
  REBIND_DETAIL="$(LC_ALL=C comm -23 <(printf '%s\n' "$listed") <(printf '%s\n' "$now") | head -1)"
  if [ -n "$REBIND_DETAIL" ]; then
    REBIND_DETAIL="재결속이 적은 뒤에 바뀌거나 없어진 파일이 있다: $REBIND_WORK/${REBIND_DETAIL%$'\t'*} — 원래 내용으로 되돌린다"
    return 1
  fi
  REBIND_DETAIL="$(LC_ALL=C comm -13 <(printf '%s\n' "$listed") <(printf '%s\n' "$now") | head -1)"
  [ -n "$REBIND_DETAIL" ] || return 0
  REBIND_DETAIL="재결속이 적은 뒤에 새로 생긴 파일이 있다: $REBIND_WORK/${REBIND_DETAIL%$'\t'*} — 적은 목록에 없는 파일이 없는 상태로 되돌린다(자동으로 지우지 않는다)"
  return 1
}

# ---------- 옛 러너 식별 ----------
_rebind_directory() { # pid → stdout: 그 프로세스의 현재 디렉터리. 알 수 없으면 1
  local dir
  if [ -d /proc/self/cwd ]; then dir="$(readlink "/proc/$1/cwd" 2>/dev/null)"; else dir="$(lsof -a -p "$1" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p')"; fi
  case "$dir" in /*) printf '%s\n' "$dir" ;; *) return 1 ;; esac
}

_rebind_processes() { ps -ww -axo pid=,command= 2>/dev/null </dev/null; }

_rebind_runners() { # → stdout: 이 worktree 의 러너일 수 있는 프로세스마다 한 줄. 관찰하지 못한 것은 있는 것으로 센다
  local list again pid command dir
  list="$(_rebind_processes)" && [ -n "$list" ] || { echo "프로세스 목록을 읽지 못했다(ps)"; return; }
  while read -r pid command; do
    case "$command" in *feature-run.sh*) ;; *) continue ;; esac
    [ "$pid" != "$$" ] || continue
    if dir="$(_rebind_directory "$pid")"; then
      [ "$dir" = "$REBIND_TREE" ] || continue
    else
      # 그 사이 끝난 프로세스다 — 다시 읽은 목록에 없을 때만
      again="$(_rebind_processes)" && [ -n "$again" ] && ! awk -v pid="$pid" '$1 == pid { found = 1 } END { exit !found }' <<< "$again" && continue
      dir="확인 불가"
    fi
    echo "pid $pid (현재 디렉터리 $dir): $command"
  done <<< "$list"
}

# ---------- 단계 ----------
_rebind_take_lock() { # → 0 이면 pid 없는 러너 잠금을 이 재결속이 쥐고 있다. 아니면 1(REBIND_DETAIL)
  local lock="$REBIND_WORK/.runner.lock" pid=""
  ! mkdir "$lock" 2>/dev/null || return 0
  if [ ! -e "$lock/pid" ]; then
    ! _rebind_done LOCKED || return 0
    # 잠금을 만들고 적기 전에 죽은 재결속의 것이거나, 지금 pid 를 쓰려는 러너의 것이다. 이 worktree 에 러너가 하나도 없을 때만 앞의 것이다
    [ -n "$REBIND_RESUMED" ] && [ -z "$(_rebind_runners)" ] && return 0
    REBIND_DETAIL="러너 잠금에 소유자가 없다(시작 중일 수 있다): $lock"
    return 1
  fi
  { IFS= read -r pid < "$lock/pid"; } 2>/dev/null
  case "$pid" in ''|*[!0-9]*) ;; *) ! kill -0 "$pid" 2>/dev/null && mv "$lock" "$lock.stale.$$" 2>/dev/null && rm -rf "$lock.stale.$$" && mkdir "$lock" 2>/dev/null && return 0 ;; esac
  REBIND_DETAIL="러너가 이 worktree 의 잠금을 쥐고 있다(pid ${pid:-읽을 수 없음}): $lock"
  return 1
}

_rebind_drop() { # 결속을 바꾸기 전, LOCKED 를 적지 못한 저널을 거둔다 — 바뀐 것이 없으므로 이을 것도 없다
  rm -f "$REBIND_JOURNAL" && rmdir "${REBIND_JOURNAL%/*}" 2>/dev/null
  return 0
}

_rebind_lock() { # LOCKED: 잠금을 쥔 채로 승인한 id 를 다시 계산하고 대상 버전을 다시 검증한 뒤에만 파일 목록을 적는다
  local id now=""
  id="$(jq -r .rebind_id "$REBIND_JOURNAL")"
  if ! _rebind_take_lock; then
    [ -e "$REBIND_WORK/.runner.lock/pid" ] || [ -z "$REBIND_RESUMED" ] || { _rebind_hold "$REBIND_DETAIL"; return; }
    _rebind_drop
    _rebind_hold "$REBIND_DETAIL"; return
  fi
  _store_step rebind-did-LOCKED
  if binding_rebind_id "$REBIND_TREE" "$FEATURE_SKILL_DIR" > "$REBIND_TMP/id"; then now="$(cat "$REBIND_TMP/id")"; fi
  if [ "$now" != "$id" ] || [ "$(cat "$REBIND_ORIGIN/$REBIND_TOKEN" 2>/dev/null)" != "$id" ] || ! release_verify "$FEATURE_SKILL_DIR"; then
    rmdir "$REBIND_WORK/.runner.lock"
    _rebind_drop
    _rebind_refuse "승인한 id($id)가 잠금 뒤의 상태와 맞지 않는다(지금 ${now:-계산할 수 없음}) — 결속을 바꾸지 않았다. 다시 조회해 승인받는다: $(_rebind_command)"; return
  fi
  printf '%s\n' "$BINDING_REBIND_FILES" > "$REBIND_TMP/files"
  _rebind_record LOCKED '.files = ($files | split("\n") | map(select(. != "") | split("\t") | {path: (.[:-1] | join("\t")), sha256: .[-1]}))' --rawfile files "$REBIND_TMP/files"
}

_rebind_keep_binding() { # OLD_BINDING_KEPT
  local copy="${REBIND_JOURNAL%/*}/runtime.json"
  [ "$(jq -cS . "$REBIND_TREE/.agent-work/runtime.json" 2>/dev/null)" = "$(jq -cS .bound "$REBIND_JOURNAL")" ] && cp "$REBIND_TREE/.agent-work/runtime.json" "$copy.tmp" && mv -f "$copy.tmp" "$copy" \
    || { _rebind_hold "이전 결속을 보관하지 못했거나 결속이 승인한 것과 다르다: $REBIND_TREE/.agent-work/runtime.json"; return; }
  _store_step rebind-did-OLD_BINDING_KEPT
  _rebind_record OLD_BINDING_KEPT
}

_rebind_switch() { # BINDING_SWITCHED
  local file="$REBIND_TREE/.agent-work/runtime.json" next="${REBIND_JOURNAL%/*}/runtime.next.json" current
  current="$(jq -cS . "$file" 2>/dev/null)"
  if [ "$current" != "$(jq -cS .target "$REBIND_JOURNAL")" ]; then
    [ "$current" = "$(jq -cS .bound "$REBIND_JOURNAL")" ] || { _rebind_hold "결속이 승인한 것과 다르다: $file"; return; }
    _rebind_files_same || { _rebind_hold "$REBIND_DETAIL"; return; }
    jq .target "$REBIND_JOURNAL" > "$next" && mv -f "$next" "$file" || { _rebind_hold "결속을 바꾸지 못했다: $file"; return; }
  fi
  _store_step rebind-did-BINDING_SWITCHED
  _rebind_record BINDING_SWITCHED
}

_rebind_verify_state() { # Read again under the runner lock, including on resumed completed steps.
  local current holds
  current="$(jq -cS . "$REBIND_TREE/.agent-work/runtime.json" 2>/dev/null)" &&
    [ "$current" = "$(jq -cS .target "$REBIND_JOURNAL")" ] ||
    { _rebind_hold "현재 결속이 재결속 대상과 다르다: $REBIND_TREE/.agent-work/runtime.json"; return; }
  _rebind_files_same || { _rebind_hold "$REBIND_DETAIL"; return; }
  holds="$(_rebind_work_holds)"
  [ -z "$holds" ] || { _rebind_hold "끝나지 않은 작업이 있다"$'\n'"$holds"; return; }
}

_rebind_verify() { # VERIFIED
  _rebind_verify_state || return
  _store_step rebind-did-VERIFIED
  _rebind_record VERIFIED
}

_rebind_old_runners() { # OLD_RUNNERS_GONE — 결속을 옛 버전에서 이미 확인한 러너가 남아 있으면 잠금을 놓지 않는다
  local alive
  alive="$(_rebind_runners)"
  [ -z "$alive" ] || { _rebind_hold "이 worktree 의 러너일 수 있는 프로세스가 남아 있다 — 끝난 뒤 잇는다. 러너 잠금은 그대로 쥐고 있다"$'\n'"$(sed 's/^/         /' <<< "$alive")"; return; }
  _rebind_done OLD_RUNNERS_GONE && return 0
  _store_step rebind-did-OLD_RUNNERS_GONE
  _rebind_record OLD_RUNNERS_GONE
}

_rebind_consume() { # TOKEN_CONSUMED
  local id token="$REBIND_ORIGIN/$REBIND_TOKEN" kept="${REBIND_JOURNAL%/*}/consumed.token"
  id="$(jq -r .rebind_id "$REBIND_JOURNAL")"
  if [ ! -f "$kept" ]; then
    [ -f "$token" ] && [ "$(cat "$token")" = "$id" ] && mv "$token" "$kept" || { _rebind_hold "승인 파일 $token 이 이 재결속의 id($id)를 담고 있지 않다"; return; }
  fi
  _store_step rebind-did-TOKEN_CONSUMED
  _rebind_record TOKEN_CONSUMED
}

_rebind_release() { # LOCK_RELEASED — 재개 때 다시 쥔 잠금 아래 현재 상태를 확인한 뒤 놓는다
  local lock="$REBIND_WORK/.runner.lock"
  _rebind_verify_state || return
  [ ! -d "$lock" ] || rmdir "$lock" || { _rebind_hold "러너 잠금을 놓지 못했다: $lock"; return; }
  _store_step rebind-did-LOCK_RELEASED
  _rebind_record LOCK_RELEASED
}

_rebind_steps() { # 처음 끝나지 않은 단계부터 끝까지
  _rebind_done LOCKED || _rebind_lock || return
  # TOKEN_CONSUMED may have been recorded before a crash. Reacquire even if
  # release happened just before that crash, then verify before finalizing.
  _rebind_take_lock || { _rebind_hold "$REBIND_DETAIL"; return; }
  _rebind_done OLD_BINDING_KEPT || _rebind_keep_binding || return
  _rebind_done BINDING_SWITCHED || _rebind_switch || return
  if _rebind_done VERIFIED; then _rebind_verify_state || return
  else _rebind_verify || return; fi
  _rebind_old_runners || return
  _rebind_done TOKEN_CONSUMED || _rebind_consume || return
  _rebind_done LOCK_RELEASED || _rebind_release || return
  echo "[rebind] 피처 $REBIND_FEATURE 의 런타임 결속을 옮겼다: $(jq -r '"\(.bound.runtime_id) → \(.target.runtime_id)"' "$REBIND_JOURNAL") (기록: $REBIND_JOURNAL)"
  echo "         다음: $(printf 'cd %q && feature-skill run --feature %q' "$REBIND_ORIGIN" "$REBIND_FEATURE")"
}

_rebind_resume() { # 끝나지 않은 저널을 같은 대상 버전으로 잇는다
  local id token="$REBIND_ORIGIN/$REBIND_TOKEN"
  REBIND_JOURNAL="$BINDING_REBIND_JOURNAL"; REBIND_RESUMED=1
  id="$(jq -r 'select(.version == 1 and (.steps | type) == "array" and (.bound | type) == "object" and (.target | type) == "object") | .rebind_id' "$REBIND_JOURNAL" 2>/dev/null)"
  [ -n "$id" ] && [ ! -L "$REBIND_JOURNAL" ] || { _rebind_refuse "재결속 저널을 읽을 수 없다: $REBIND_JOURNAL"; return; }
  [ "$(jq -r '"\(.target.runtime_id) \(.target.manifest_sha256)"' "$REBIND_JOURNAL")" = "$(binding_runtime_id) $(_runtime_artifact_sha256 "$FEATURE_SKILL_DIR/release-manifest.json")" ] \
    || { _rebind_refuse "끝나지 않은 재결속 $id 의 대상은 $(jq -r .target.runtime_id "$REBIND_JOURNAL") 이다 — 그 버전의 feature-skill.sh 로 잇는다: $STORE_HOME/versions/$(jq -r .target.runtime_id "$REBIND_JOURNAL")/scripts/feature-skill.sh"; return; }
  ! _rebind_owner_alive || { _rebind_refuse "다른 재결속이 진행 중이다(pid $(jq -r .owner.pid "$REBIND_JOURNAL"))"; return; }
  [ ! -f "$token" ] || [ "$(cat "$token")" = "$id" ] || { _rebind_refuse "끝나지 않은 재결속 $id 가 있는데 승인 파일 $token 은 다른 id 다"; return; }
  _rebind_write '.owner = {pid: $pid, start: $start}' --arg pid "$$" --arg start "$(_store_process_start "$$")" || { _rebind_hold "저널을 쓰지 못했다: $REBIND_JOURNAL"; return; }
  _rebind_steps
}

rebind_run() { # feature_id mode(preview|apply) → 조회는 0. 적용은 0 끝남 / 2 보류 / 1 거부
  local mode="$2" id bound lock_hold holds unsupported="" verdict=compatible token
  REBIND_RESUMED=""
  _rebind_locate "$1" || return
  REBIND_TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-skill-rebind-XXXXXX")" || { _rebind_refuse "임시 디렉터리를 만들지 못했다"; return; }
  trap '_migrate_mutex_release; rm -rf "$REBIND_TMP"' EXIT
  if [ "$mode" = apply ]; then
    # 저널의 소유자 확인과 갱신은 원자적이지 않다 — 두 재결속이 함께 넘겨받지 못하게 worktree 마다 하나만 들어온다
    _migrate_mutex "$REBIND_TREE" || { _rebind_refuse "다른 재결속이 진행 중이다(pid $(sed -n 1p "$(_migrate_lock_dir "$REBIND_TREE")/owner" 2>/dev/null || echo '알 수 없음'))"; return; }
    binding_read "$REBIND_TREE" || { binding_invalid_message; return 1; }
  fi
  bound="$(jq -r .runtime_id <<< "$BINDING_JSON")"
  if binding_rebind_pending "$REBIND_TREE"; then
    [ "$mode" != apply ] || { _rebind_resume; return; }
    printf 'bound=%s\ntarget=%s\nfeature=%s\nworktree=%s\n' "$bound" "$(binding_runtime_id)" "$1" "$REBIND_TREE"
    printf 'hold=%s\n' "끝나지 않은 재결속이 있다: $BINDING_REBIND_JOURNAL (끝낸 단계: $(jq -r '.steps | join(" ")' "$BINDING_REBIND_JOURNAL" 2>/dev/null || echo '읽을 수 없음'))"
    printf 'next=%s\n' "$(_rebind_command --apply)"
    return 0
  fi
  [ "$bound" != "$(binding_runtime_id)" ] || { echo "[rebind] 피처 $1 은 이미 이 버전($bound)에 결속돼 있다 — 할 일이 없다"; return 0; }

  binding_rebind_id "$REBIND_TREE" "$FEATURE_SKILL_DIR" > "$REBIND_TMP/id" || { _rebind_refuse "권위 파일을 읽지 못했다: $REBIND_WORK"; return; }
  id="$(cat "$REBIND_TMP/id")"; token="$REBIND_ORIGIN/$REBIND_TOKEN"
  lock_hold="$(_rebind_lock_hold)"
  holds="$(printf '%s\n%s\n' "$lock_hold" "$(_rebind_work_holds)" | sed '/^$/d')"
  if [ "$mode" = apply ]; then
    [ -z "$holds" ] || { _rebind_hold "끝나지 않은 작업이 있다"$'\n'"$(sed 's/^/         /' <<< "$holds")"; return; }
    [ -f "$token" ] && [ ! -L "$token" ] && [ "$(cat "$token")" = "$id" ] \
      || { _rebind_refuse "승인 파일 $token 에 지금 상태의 재결속 id 한 줄이 있어야 한다 — 조회해 사용자 승인을 받는다: $(_rebind_command)"; return; }
  fi
  # 러너가 잠금을 쥔 동안에는 호환 검사가 돌 수 없다 — 판정하지 못한 것을 지원하지 않는 것으로 알리지 않는다
  if [ -n "$lock_hold" ]; then verdict=unchecked; else unsupported="$(_rebind_unsupported "$id")"; fi
  [ -z "$unsupported" ] || verdict=unsupported
  if [ "$mode" = apply ]; then
    [ "$verdict" = compatible ] || { _rebind_refuse "대상 버전이 이 피처의 기록을 그대로 읽지 못한다"$'\n'"$(sed 's/^/         /' <<< "$unsupported")"; return; }
    _rebind_open "$id" || { _rebind_refuse "저널을 만들지 못했다: $REBIND_JOURNAL"; return; }
    _store_step rebind-opened
    _rebind_steps; return
  fi

  printf 'bound=%s\ntarget=%s\nfeature=%s\nworktree=%s\nstate_fingerprint=%s\nrebind_id=%s\ncompatibility=%s\n' \
    "$bound" "$(binding_runtime_id)" "$1" "$REBIND_TREE" "$BINDING_REBIND_STATE" "$id" "$verdict"
  [ -z "$unsupported" ] || sed 's/^/unsupported=/' <<< "$unsupported"
  [ -z "$holds" ] || sed 's/^/hold=/' <<< "$holds"
  if [ "$verdict" = unsupported ]; then printf 'next=%s\n' "결속된 버전 $bound 로 계속한다: $(printf 'cd %q && feature-skill run --feature %q' "$REBIND_ORIGIN" "$1")"
  elif [ -n "$holds" ]; then printf 'next=%s\n' "보류 사유를 해결한 뒤 다시 조회한다: $(_rebind_command)"
  else printf 'next=%s\n' "사용자가 승인하면 rebind_id 한 줄을 $token 에 쓴 뒤 실행한다: $(_rebind_command --apply)"; fi
}
