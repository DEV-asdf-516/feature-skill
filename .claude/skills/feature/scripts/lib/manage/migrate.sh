#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/manage/migrate.sh — 종전 설치(프로젝트 안의 스킬 사본)를 공용 런타임용 프로젝트로 한 번 옮긴다
# scripts/feature-skill.sh 만 source 하고 manage/project.sh 의 project_init 이 부른다(manage/store.sh·select.sh·project.sh 의 함수를 쓴다). 정의와 상수뿐이다.
# 순서: 열린 저널 복구 → 진행 중 피처 조사 → 파일 분류 → 설정 비교 → 계획 출력 → 스테이징 → 저널 → 옛 파일 옮기기 → 새 파일 놓기 → 최종 검사 → 저널 닫기.
#   저널을 쓰기 전에는 프로젝트의 보이는 파일을 바꾸지 않는다. 저널을 쓴 뒤의 변경은 전부 저널에 적힌 rename 이고, 거꾸로 되풀이하면 종전 설치로 돌아간다.
#   .agent-work/migration.json                           저널. 이관이 열려 있는 동안에만 있다(있으면 select.sh 가 피처 시작을 거부한다)
#   .agent-work/migration-staging/                       놓을 새 파일과 소유 프로세스 기록
#   .agent-work/archive/embedded-install/<시각>/         옛 관리 파일(프로젝트와 같은 경로), manifest.json, 닫은 저널(migration.json)
# 사용자 파일은 지우지 않는다. 지우는 것은 이 파일이 스테이징에 만든 사본과 빈 디렉터리뿐이다.
# =============================================================
MIGRATE_JOURNAL=".agent-work/migration.json"
MIGRATE_STAGING=".agent-work/migration-staging"
MIGRATE_ARCHIVES=".agent-work/archive/embedded-install"
MIGRATE_ROOTS=".claude/skills/feature .claude/skills/feature-patch"
MIGRATE_OLD_CONFIG=".claude/skills/feature/config.sh"
MIGRATE_ENTRIES=".claude/skills/feature/scripts/feature-run.sh .claude/skills/feature/scripts/feature-patch.sh .claude/skills/feature/scripts/feature-recovery.sh
  .claude/skills/feature/scripts/native-agent-bridge.sh .claude/skills/feature/scripts/native-continuation.sh .claude/skills/feature/scripts/codex-app-server.sh
  .claude/skills/feature/scripts/runner-watch.sh .claude/skills/feature/scripts/parent-usage.sh .claude/skills/feature/scripts/compact-policy.sh feature-live"
MIGRATE_AGENT_MARKER='# managed-by: feature-skill native-agent'   # native-agent-bridge.sh 의 NATIVE_MANAGED_PREFIX 와 같다
MIGRATE_PROBE="feature-skill-probe"
MIGRATE_TMP=""
MIGRATE_DETAIL=""   # 실패 사유
MIGRATE_LOCKS=""    # 이 프로세스가 잡은 러너 잠금 디렉터리(한 줄에 하나)
MIGRATE_MADE_DIRS="" # 잠금을 잡으려고 만든 작업 디렉터리(비어 있으면 놓을 때 지운다)
MIGRATE_MUTEX=""    # 이 프로세스가 쥔 이관·init 잠금 디렉터리($STORE_HOME/locks/project-<경로 해시>)

_migrate_exists() { [ -e "$1" ] || [ -L "$1" ]; }

# ---------- 진행 중 피처 조사 ----------
_migrate_finalized() { # feature.json → 0 이면 그 worktree 의 피처는 반영과 정리가 끝났다
  local id source created record
  { IFS= read -r id; IFS= read -r source; IFS= read -r created; } < <(jq -r '.feature // "", .source_root // "", .created_at // ""' "$1" 2>/dev/null)
  [ -n "${id:-}" ] && [ -n "${source:-}" ] && [ -n "${created:-}" ] && record="$(feature_finalize_latest_record "$source" "$id")" \
    && jq -e --arg c "$created" '.status == "FINALIZED" and .bootstrap_created_at == $c' "$record" >/dev/null 2>&1
}

_migrate_holds() { # 작업 디렉터리(WORK_DIR) → stdout: 이관을 막는 상태마다 한 줄. 읽을 수 없는 기록은 막는 쪽으로 본다
  local dir="$1" pid="" file state
  [ -r "$dir" ] && [ -x "$dir" ] || { echo "상태 디렉터리를 읽을 수 없다: $dir"; return 0; }
  if _migrate_exists "$dir/.runner.lock"; then
    { IFS= read -r pid < "$dir/.runner.lock/pid"; } 2>/dev/null
    case "$pid" in
      ''|*[!0-9]*) echo "러너 잠금의 소유자를 읽을 수 없다(시작 중일 수 있다): $dir/.runner.lock" ;;
      "$$") ;;   # 이관이 잡은 잠금이다(_migrate_claim)
      *) ! kill -0 "$pid" 2>/dev/null || echo "러너가 실행 중이다(pid $pid)" ;;
    esac
  fi
  if [ -d "$dir/native-agent" ] && [ ! -x "$dir/native-agent" ]; then echo "native 요청을 읽을 수 없다: $dir/native-agent"
  elif _migrate_exists "$dir/native-agent/pending.json"; then
    echo "수용하지 않은 native 요청이 있다($(jq -r '"\(.role // "?") \(.request_id // "?")"' "$dir/native-agent/pending.json" 2>/dev/null || echo '읽을 수 없음'))"
  fi
  for file in "$dir"/.session-*.codex-turn.json; do
    _migrate_exists "$file" || continue
    state="$(jq -r '.state // ""' "$file" 2>/dev/null)"
    case "$state" in
      PREPARED|THREAD_READY|FAILED_BEFORE_SEND|CONSUMED|ACCEPTED|TURN_FAILED|REJECTED|DISCARDED_BY_USER) ;;
      *) echo "결과가 확정되지 않은 Codex App Server 호출이 있다(상태 ${state:-읽을 수 없음}): $file" ;;
    esac
  done
  state=""; [ ! -f "$dir/run-state.json" ] || state="$(jq -r '.status // ""' "$dir/run-state.json" 2>/dev/null)"
  if _migrate_exists "$dir/feature.json"; then
    _migrate_finalized "$dir/feature.json" || echo "원본에 반영(finalize)하고 정리하지 않은 피처 worktree 다(run-state: ${state:-없거나 읽을 수 없음})"
  elif _migrate_exists "$dir/run-state.json"; then
    case "$state" in DONE|FINALIZED|USER_ACCEPTED_UNAPPROVED) ;; *) echo "끝나지 않은 실행이 있다(run-state: ${state:-읽을 수 없음})" ;; esac
  fi
}

migrate_examine() { # project → stdout: 이관을 막는 피처마다 JSON 한 줄 {feature, path, reasons, command}. 조사하지 못하면 1(사유는 stderr). 프로젝트에는 아무것도 쓰지 않는다
  # $MIGRATE_TMP/dirs 에 프로젝트와, 작업 디렉터리가 있는 working tree 마다의 작업 디렉터리를 남긴다(첫 줄이 프로젝트의 것) — _migrate_claim 이 읽는다
  local project="$1" work_dir="" trees record tree dir seen=$'\n' reasons id branch command
  if [ -f "$project/$MIGRATE_OLD_CONFIG" ]; then
    # 호출한 셸의 WORK_DIR 이 아니라 종전 설치가 쓰던 값이어야 한다
    work_dir="$(unset WORK_DIR; FEATURE_SKILL_DIR="$project/.claude/skills/feature"; _select_work_dir "$project/$MIGRATE_OLD_CONFIG" "$project")" \
      || { echo "$project/$MIGRATE_OLD_CONFIG 에서 WORK_DIR 을 평가하지 못했다" >&2; return 1; }
  fi
  local WORK_DIR="${work_dir:-.agent-work}"
  case "$WORK_DIR" in /*) echo "$WORK_DIR" ;; *) echo "$project/$WORK_DIR" ;; esac > "$MIGRATE_TMP/dirs"
  trees="$MIGRATE_TMP/worktrees"
  git -C "$project" worktree list --porcelain -z > "$trees" && [ -s "$trees" ] || { echo "git worktree list 가 실패했다: $project" >&2; return 1; }
  while IFS= read -r -d '' record; do
    case "$record" in "worktree "*) tree="${record#worktree }" ;; *) continue ;; esac
    case "$WORK_DIR" in /*) dir="$WORK_DIR" ;; *) dir="$tree/$WORK_DIR" ;; esac
    case "$seen" in *$'\n'"$dir"$'\n'*) continue ;; esac
    seen="$seen$dir"$'\n'
    _migrate_exists "$dir" || continue
    printf '%s\n' "$dir" >> "$MIGRATE_TMP/dirs"
    reasons="$(_migrate_holds "$dir")"
    [ -n "$reasons" ] || continue
    id="$(jq -r '.feature // ""' "$dir/feature.json" 2>/dev/null)" || id=""
    command="$(printf 'cd %q && bash %q' "$tree" "$project/.claude/skills/feature/scripts/feature-run.sh")"
    if [ -n "$id" ]; then
      branch="$(jq -r '.branch // ""' "$dir/feature.json")"
      command="$(printf 'cd %q && bash .claude/skills/feature/scripts/feature-run.sh --feature %q' "$project" "$id")"
      [ "$branch" = "$(feature_branch_name "$id")" ] || command="$command $(printf -- '--branch %q' "$branch")"
      [ "$tree" = "$(feature_worktree_path "$id" "$(cd "$project" && feature_main_root)")" ] || command="$command $(printf -- '--worktree %q' "$tree")"
    fi
    jq -cn --arg f "${id:-$(basename "$tree")}" --arg p "$tree" --arg r "$reasons" --arg c "$command" '{feature: $f, path: $p, reasons: ($r | split("\n")), command: $c}' || return 1
  done < "$trees"
}

_migrate_hold() { # project 피처(JSON 줄, 조사 실패면 빈 값) — 이관을 미룬다
  {
    echo "[HOLD] MIGRATION_HELD: 종전 설치의 이관을 미룬다 — $1. 아무것도 바꾸지 않았고, 종전 설치로 기존 피처와 새 피처를 계속 실행할 수 있다"
    if [ -n "$2" ]; then
      jq -r '"  - \(.feature) (\(.path))", (.reasons[] | "      상태: \(.)"), "      이어가기: \(.command)"' <<< "$2"
      echo "  각 피처를 종전 설치로 끝까지 마친다(DONE 뒤에는 같은 명령에 --finalize). 필요 없는 피처의 worktree 는 사용자가 직접 지운다(git worktree remove <경로>)."
    else echo "  진행 중인 피처를 조사하지 못했다(위 오류) — 원인을 고친다."; fi
    echo "  그 뒤 feature-skill init 을 다시 실행한다. 이 보류를 건너뛰는 옵션은 없다."
  } >&2
  exit 2
}

# ---------- 종전 러너와의 경계 ----------
# 종전 설치의 러너는 이 저장소가 바꿀 수 없는 코드다. 그 러너가 지키는 경계는 작업 디렉터리의 .runner.lock(mkdir + pid)뿐이다:
#   같은 트리의 러너는 그 잠금을 원자적으로 잡고, 새 피처의 부트스트랩은 원본 트리의 잠금이 살아 있으면 worktree 를 만들지 않는다.
# 이관은 조사를 통과한 뒤 그 잠금을 같은 방식으로 잡고, 잡은 채로 다시 조사하고, 이관을 닫거나 되돌릴 때까지 쥔다.
# 종전 부트스트랩의 원본 트리 잠금 확인은 확인 뒤에 worktree 를 만든다 — 잠금을 잡기 직전에 그 확인을 지난 피처는 검사 뒤의 worktree 목록 비교로 알아본다.
# 프로젝트를 바꾸는 init 은 복구·이관·파일 놓기 전부를 이 잠금 안에서 한다(project_init 이 처음에 잡고 끝날 때 놓는다).
# 러너 잠금의 stale 판정과 교체는 원자적이지 않고, 이관 중에 다른 init 이 기본 파일을 놓으면 이관도 되돌리기도 막힌다 — 두 init 이 함께 바꾸지 않게 한다.
# 잠금은 프로젝트 밖(공용 저장소)에 둔다 — 바꿀 것이 없는 init 이 프로젝트에 흔적(디렉터리·수정 시각)을 남기지 않는다.
_migrate_lock_dir() { # project → stdout: 그 프로젝트(원본 working tree 경로)의 이관·init 잠금 디렉터리
  # git hash-object 는 실행 위치 저장소의 해시 형식(SHA-1/SHA-256)을 따른다 — 어디서 실행해도 같은 이름이어야 한다
  printf '%s/locks/project-%s' "$STORE_HOME" "$(printf '%s' "$1" | { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi; } | cut -c1-64)"
}

_migrate_mutex() { # project → 0 이면 이 프로세스가 이관·init 잠금을 쥔다. 살아 있는 소유자나 소유자를 쓰는 중인 잠금은 빼앗지 않는다(1)
  local dir start rc=1
  dir="$(_migrate_lock_dir "$1")" || return 1
  [ "$MIGRATE_MUTEX" != "$dir" ] || return 0
  start="$(_store_process_start "$$")" && [ -n "$start" ] && mkdir -p "${dir%/*}" || return 1
  if mkdir "$dir" 2>/dev/null; then
    printf '%s\n%s\n' "$$" "$start" > "$dir/owner.$$" && mv -f "$dir/owner.$$" "$dir/owner" || { rm -rf "$dir"; return 1; }
  else
    # 넘겨받기는 takeover 를 만든 하나만, 그 안에서 소유자가 여전히 없는지 다시 본 뒤에 한다(store.sh 의 _store_lock_takeover 와 같다)
    _store_owner_gone "$dir/owner" && mkdir "$dir/takeover" 2>/dev/null || return 1
    ! _store_owner_gone "$dir/owner" || { printf '%s\n%s\n' "$$" "$start" > "$dir/owner.$$" && mv -f "$dir/owner.$$" "$dir/owner" && rc=0; }
    rmdir "$dir/takeover" 2>/dev/null
    [ "$rc" = 0 ] || return 1
  fi
  MIGRATE_MUTEX="$dir"
  rm -rf "$dir".released.*
}

_migrate_mutex_release() { # rename 으로 먼저 치운다 — 지우다 끝나도 소유자 없는 잠금이 남지 않는다
  if [ -n "$MIGRATE_MUTEX" ] && [ "$(head -1 "$MIGRATE_MUTEX/owner" 2>/dev/null)" = "$$" ]; then
    mv "$MIGRATE_MUTEX" "$MIGRATE_MUTEX.released.$$" && rm -rf "$MIGRATE_MUTEX.released.$$"
  fi
  MIGRATE_MUTEX=""
  return 0
}

migrate_lock() { # project — 프로젝트를 바꾸는 init 의 처음. 끝날 때(EXIT) 놓는다. 이미 쥐고 있으면 그대로다. 못 잡으면 exit 1(아무것도 바꾸지 않았다)
  local dir
  dir="$(_migrate_lock_dir "$1")"
  [ "$MIGRATE_MUTEX" != "$dir" ] || return 0
  _migrate_mutex "$1" || store_fail "다른 init 이 이 프로젝트를 이관하거나 준비하는 중이다(pid $(sed -n 1p "$dir/owner" 2>/dev/null || echo '알 수 없음')) — 끝난 뒤 다시 실행한다. 아무것도 바꾸지 않았다. 그런 프로세스가 없는데 계속 이러면 $dir 을 지운다"
  trap _migrate_mutex_release EXIT
}

_migrate_claim_one() { # lock-dir → 0 이면 이 프로세스가 쥐고 있다. 살아 있는 소유자나 pid 를 쓰는 중인 잠금은 빼앗지 않는다
  local pid=""
  if ! mkdir "$1" 2>/dev/null; then
    { IFS= read -r pid < "$1/pid"; } 2>/dev/null
    case "$pid" in "$$") return 0 ;; ''|*[!0-9]*) return 1 ;; esac
    ! kill -0 "$pid" 2>/dev/null || return 1
    mv "$1" "$1.stale.$$" 2>/dev/null && rm -rf "$1.stale.$$" && mkdir "$1" 2>/dev/null || return 1
  fi
  printf '%s\n' "$$" > "$1/pid" || { rmdir "$1" 2>/dev/null; return 1; }
  MIGRATE_LOCKS="$MIGRATE_LOCKS$1"$'\n'
}

_migrate_claim() { # → $MIGRATE_TMP/dirs 의 러너 잠금을 모두 잡는다(프로젝트의 작업 디렉터리는 없으면 만든다). 못 잡은 잠금이 있으면 1(MIGRATE_DETAIL)
  local dir first=1
  while IFS= read -r dir; do
    if [ "$first" = 1 ] && [ ! -d "$dir" ]; then mkdir -p "$dir" && MIGRATE_MADE_DIRS="$MIGRATE_MADE_DIRS$dir"$'\n'; fi
    first=0
    _migrate_claim_one "$dir/.runner.lock" || { MIGRATE_DETAIL="러너 잠금을 잡지 못했다: $dir/.runner.lock"; return 1; }
  done < "$MIGRATE_TMP/dirs"
}

_migrate_release() { # 이 프로세스가 잡은 잠금만 놓는다
  local dir
  while IFS= read -r dir; do
    [ -n "$dir" ] && [ "$(head -1 "$dir/pid" 2>/dev/null)" = "$$" ] && rm -rf "$dir"
  done <<< "$MIGRATE_LOCKS"
  while IFS= read -r dir; do [ -z "$dir" ] || rmdir "$dir" 2>/dev/null; done <<< "$MIGRATE_MADE_DIRS"
  MIGRATE_LOCKS=""; MIGRATE_MADE_DIRS=""
  return 0
}

_migrate_trees_same() { # project → 0 이면 working tree 목록에 첫 조사 뒤로 생긴 것이 없다. 아니면 1(MIGRATE_DETAIL)
  # 기준은 잠금을 잡기 전의 첫 조사다 — 잠금 뒤의 재조사를 기준으로 삼으면, 잠금 직전에 부트스트랩을 지난 러너가 그사이 만든 worktree 가 기준에 들어간다
  local added
  git -C "$1" worktree list --porcelain -z > "$MIGRATE_TMP/worktrees.now" || { MIGRATE_DETAIL="git worktree list 가 실패했다: $1"; return 1; }
  added="$(LC_ALL=C comm -13 <(tr '\0' '\n' < "$MIGRATE_TMP/worktrees.examined" | sed -n 's/^worktree //p' | LC_ALL=C sort) \
    <(tr '\0' '\n' < "$MIGRATE_TMP/worktrees.now" | sed -n 's/^worktree //p' | LC_ALL=C sort))"
  [ -z "$added" ] || { MIGRATE_DETAIL="이관을 조사한 뒤에 worktree 가 생겼다(종전 설치의 러너가 피처를 시작했을 수 있다): $(head -1 <<< "$added")"; return 1; }
}

_migrate_recover_lock() { # project — 중단된 이관을 되돌리거나 닫는 동안 종전 러너가 시작하지 않게 잠금을 잡는다. 못 잡으면 exit 1(저널 그대로)
  MIGRATE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-skill-migrate-XXXXXX")" && MIGRATE_TMP="$(cd "$MIGRATE_TMP" && pwd -P)" \
    || store_fail "MIGRATION_INTERRUPTED: 임시 디렉터리를 만들지 못했다 — 아무것도 바꾸지 않았다"
  trap '_migrate_release; _migrate_mutex_release; rm -rf "$MIGRATE_TMP"' EXIT
  migrate_examine "$1" > /dev/null || store_fail "MIGRATION_INTERRUPTED: 러너 잠금을 잡을 working tree 를 조사하지 못했다(위 오류) — 아무것도 바꾸지 않았다"
  _migrate_claim || store_fail "MIGRATION_INTERRUPTED: $MIGRATE_DETAIL — 그 잠금의 러너가 끝난 뒤 feature-skill init 을 다시 실행한다. 아무것도 바꾸지 않았다"
}

_migrate_recover_unlock() {
  _migrate_release
  rm -rf "$MIGRATE_TMP"; MIGRATE_TMP=""
  trap _migrate_mutex_release EXIT
}

# ---------- 파일 분류 ----------
_migrate_list() { # project → stdout: 종전 설치의 관리 위치에 있는 파일(디렉터리가 아닌 항목)의 상대 경로. 이미 공용용인 파일은 뺀다
  local path replaced
  cd "$1" || return 1
  replaced=" $(echo $PROJECT_DELEGATORS $MIGRATE_ENTRIES) "
  {
    for path in $MIGRATE_ROOTS; do [ ! -d "$path" ] || find "$path" ! -type d || return 1; done
    for path in $PROJECT_DELEGATORS feature-live; do
      case "$path" in .claude/skills/*) ;; *) ! _migrate_exists "$path" || printf '%s\n' "$path" ;; esac
    done
  } | while IFS= read -r path; do
    case "$replaced" in
      *" $path "*) ! grep -qE "^($PROJECT_DELEGATOR_MARKER|$PROJECT_ENTRY_MARKER)" "$path" 2>/dev/null || continue ;;
    esac
    printf '%s\n' "$path"
  done
}

migrate_classify() { # project version-dir → stdout: "<shipped | modified | user>\t<상대 경로>". 근거는 그 버전의 templates/shipped-files.tsv 와 파일 내용뿐이다
  local files="$MIGRATE_TMP/files" path
  (_migrate_list "$1") > "$files" || return 1
  : > "$files.regular"; : > "$files.ids"
  while IFS= read -r path; do [ ! -f "$1/$path" ] || [ -L "$1/$path" ] || printf '%s\n' "$path"; done < "$files" > "$files.regular"
  # 저장소 밖에서 계산해야 저장소의 해시 형식·필터와 무관한 SHA-1 id 다
  sed "s|^|$(printf '%s' "$1/" | sed 's/[&|\\]/\\&/g')|" "$files.regular" \
    | (cd / && env -u GIT_DIR -u GIT_WORK_TREE -u GIT_DEFAULT_HASH git hash-object --no-filters --stdin-paths) > "$files.ids" || return 1
  paste "$files.ids" "$files.regular" > "$files.hashed"
  LC_ALL=C awk -F'\t' -v skill=".claude/skills/feature/" '
    FILENAME == ARGV[1] { known[$1] = 1; shipped[$1 "\t" $2] = 1; next }
    FILENAME == ARGV[2] { id[$2] = $1; next }
    {
      name = index($0, skill) == 1 ? substr($0, length(skill) + 1) : ""
      if (name ~ /^config\.sh($|\.)/ || name ~ /^specs\// || $0 ~ /\.local\.md$/) class = "user"
      else if (name ~ /^(bin|\.runtime-gen-[^\/]*)\//) class = "shipped"
      else if (!($0 in known)) class = "user"
      else class = (($0 "\t" id[$0]) in shipped) ? "shipped" : "modified"
      print class "\t" $0
    }' "$2/templates/shipped-files.tsv" "$files.hashed" "$files" || return 1
  for path in "$1"/.claude/agents/feature-*.md; do
    [[ "${path##*/}" =~ ^feature-[a-z]+\.md$ ]] && grep -q "^$MIGRATE_AGENT_MARKER" "$path" 2>/dev/null \
      && printf '%s\t%s\n' "$(_migrate_definition_class "$path" "$1" "$2")" "${path#"$1"/}"
  done
  return 0
}

# 관리 표식이 있어도 내용이 손으로 고쳐졌으면 이관 뒤에는 효력이 없다. 정의가 스스로 적은 모델·effort·표식으로 템플릿(종전 설치의 것, 없으면 이 버전의 것)을 렌더링해 같은지 본다.
_migrate_definition_class() { # definition-file project version-dir → stdout: shipped | modified
  local file="$1" role model effort marker template
  role="$(basename "$file" .md)"
  model="$(sed -n 's/^model: //p' "$file" | head -1)"; effort="$(sed -n 's/^effort: //p' "$file" | head -1)"; marker="$(grep -m1 "^$MIGRATE_AGENT_MARKER" "$file")"
  for template in "$2/.claude/skills/feature/agents/$role.md" "$3/agents/$role.md"; do
    [ -f "$template" ] || continue
    [ "$(NATIVE_MODEL="$model" NATIVE_EFFORT="$effort" NATIVE_MANAGED_MARKER="$marker" envsubst '${NATIVE_MODEL} ${NATIVE_EFFORT} ${NATIVE_MANAGED_MARKER}' < "$template")" != "$(cat "$file")" ] || { echo shipped; return 0; }
  done
  echo modified
}

_migrate_units() { # 분류(stdin) → stdout: 옮길 단위 — 사용자 파일이 하나도 없는 가장 위의 관리 디렉터리, 없으면 파일
  LC_ALL=C awk -F'\t' -v roots="$MIGRATE_ROOTS" '
    BEGIN { count = split(roots, root, " ") }
    function inside(dir,   i) { for (i = 1; i <= count; i++) if (dir == root[i] || index(dir, root[i] "/") == 1) return 1; return 0 }
    $1 == "user" { dir = $2; while (sub(/\/[^\/]*$/, "", dir)) kept[dir] = 1; next }
    { path[++total] = $2 }
    END {
      for (i = 1; i <= total; i++) {
        unit = path[i]; parts = split(path[i], part, "/"); dir = part[1]
        for (j = 2; j <= parts; j++) {
          if (inside(dir) && !(dir in kept)) { unit = dir; break }
          dir = dir "/" part[j]
        }
        if (!(unit in seen)) { seen[unit] = 1; print unit }
      }
    }'
}

# ---------- 설정 비교 ----------
_migrate_settings() { # config-file runtime-dir project → stdout: 깨끗한 환경에서 한 번, 설정이 환경에서 받는 변수마다 시험값을 준 환경에서 한 번씩 평가한 값
  local clean names name
  clean=(-i "PATH=$PATH" "HOME=$HOME" "TMPDIR=${TMPDIR:-/tmp}")
  names="$(_project_config_names "$1")"
  _project_evaluate "$1" "$2" "$3" "$names" "${clean[@]}"
  for name in $(grep -oE '\$\{[A-Za-z_][A-Za-z0-9_]*:?[-=+]' "$1" | sed 's/^..//; s/[-:=+]*$//' | LC_ALL=C sort -u); do
    _project_evaluate "$1" "$2" "$3" "$names" "${clean[@]}" "$name=$MIGRATE_PROBE" | sed "s/^/[환경에 $name 이 있을 때] /"
  done
}

_migrate_replace() { # from to — stdin 의 문자열을 글자 그대로 바꾼다(bash 3.2 의 ${값//…} 은 긴 값에서 분 단위로 걸린다)
  FROM="$1" TO="$2" awk '{ line = $0; out = ""; while (at = index(line, ENVIRON["FROM"])) { out = out substr(line, 1, at - 1) ENVIRON["TO"]; line = substr(line, at + length(ENVIRON["FROM"])) } print out line }'
}

_migrate_settings_differ() { # 종전-값 새-값 → 다르면 0 이고 MIGRATE_DETAIL 에 설정 이름과 두 값
  [ "$1" != "$2" ] || return 1
  case "$2" in "$PROJECT_EVAL_FAILED"*) MIGRATE_DETAIL="         새 위치의 설정 파일을 읽지 못한다(옆에 있는 다른 파일을 읽는 줄이 있는지 확인한다)"; return 0 ;; esac
  MIGRATE_DETAIL="$(diff <(printf '%s\n' "$1") <(printf '%s\n' "$2") | awk '
    sub(/^< /, "") { old[++olds] = $0; next }
    sub(/^> /, "") { new[++news] = $0 }
    END { for (i = 1; i <= 5 && (i <= olds || i <= news); i++) { if (i <= olds) print "         종전: " old[i]; if (i <= news) print "         새 위치: " new[i] } }')"
  return 0   # diff 는 다르면 1 로 끝난다
}

_migrate_source_config() { # project version-dir → stdout: 이관 뒤 적용될 설정의 원본 파일
  if [ -f "$1/$PROJECT_CONFIG" ]; then printf '%s\n' "$1/$PROJECT_CONFIG"
  elif [ -f "$1/$MIGRATE_OLD_CONFIG" ]; then printf '%s\n' "$1/$MIGRATE_OLD_CONFIG"
  else local config; config="$(_project_config "$1")"; printf '%s\n' "${config:-$2/templates/project/config.sh}"; fi
}

_migrate_definitions() { # project version-dir 원본-설정 → $MIGRATE_TMP/agents 에 이관 뒤의 agent 정의. 실패하면 1(MIGRATE_DETAIL)
  mkdir -p "$MIGRATE_TMP/agents" && _project_trial "$1" "$2" "$3" "$MIGRATE_TMP/agents-project" \
    && MIGRATE_DETAIL="$(_project_expected_definitions "$MIGRATE_TMP/agents-project" "$2" "$MIGRATE_TMP/agents")"
}

# ---------- 계획 ----------
_migrate_gone() { # project path → 0 이면 옛 파일을 옮긴 뒤 그 경로가 비어 있다
  local at="$2"
  _migrate_exists "$1/$2" || return 0
  while :; do
    ! grep -qxF -- "$at" "$MIGRATE_TMP/units" || return 0
    case "$at" in */*) at="${at%/*}" ;; *) return 1 ;; esac
  done
}

_migrate_new_files() { # project version-dir 원본-설정 → stdout: 놓을 파일마다 "<원본 파일>\t<프로젝트 경로>\t<권한>"
  local name path mode source
  while read -r name path mode; do
    source="$2/templates/project/$name"
    if [ "$path" = "$PROJECT_CONFIG" ]; then
      case "$3" in "$1/$MIGRATE_OLD_CONFIG") source="$3" ;; "$2"/*) ;; *) continue ;; esac
    fi
    ! _migrate_gone "$1" "$path" || printf '%s\t%s\t%s\n' "$source" "$path" "$mode"
  done < <(_project_templates "$2/templates/project")
  for path in $MIGRATE_ENTRIES; do
    _migrate_exists "$1/$path" && _migrate_gone "$1" "$path" && printf '%s\t%s\t%s\n' "$2/templates/project/script-entry.sh" "$path" 755
  done
  for source in "$MIGRATE_TMP"/agents/*.md; do
    path=".claude/agents/${source##*/}"
    [ ! -f "$source" ] || ! _migrate_gone "$1" "$path" || printf '%s\t%s\t%s\n' "$source" "$path" 644
  done
}

_migrate_steps() { # project archive → stdout: 저널의 단계 "<archive | place>\t<from>\t<to>". 새 파일은 옛 파일을 옮긴 뒤 없는 가장 위의 디렉터리째 놓는다
  local unit path at rest
  while IFS= read -r unit; do printf 'archive\t%s\t%s\n' "$unit" "$2/$unit"; done < "$MIGRATE_TMP/units"
  while IFS=$'\t' read -r _ path _; do
    at=""; rest="$path"
    while case "$rest" in */*) true ;; *) false ;; esac; do
      at="$at${at:+/}${rest%%/*}"; rest="${rest#*/}"
      if _migrate_gone "$1" "$at"; then path="$at"; break; fi
    done
    printf 'place\t%s\t%s\n' "$MIGRATE_STAGING/new/$path" "$path"
  done < "$MIGRATE_TMP/new" | awk '!seen[$0]++'
  printf 'place\t%s\t%s\n' "$MIGRATE_STAGING/manifest.json" "$2/manifest.json"
}

_migrate_print_plan() { # project version-dir archive
  local class path
  echo "[migrate] 종전 설치를 공용 런타임으로 옮긴다: $1 (런타임 $(_store_short "$(basename "$2")"))"
  echo "  관리 파일 중 배포된 그대로 $(grep -c '^shipped' "$MIGRATE_TMP/classes")개, 고친 것 $(grep -c '^modified' "$MIGRATE_TMP/classes")개 — 사용자 파일 $(grep -c '^user' "$MIGRATE_TMP/classes")개"
  while IFS= read -r path; do echo "  옮긴다: $1/$path → $1/$3/$path"; done < "$MIGRATE_TMP/units"
  sed -n "s/^modified$(printf '\t')//p" "$MIGRATE_TMP/classes" | while IFS= read -r path; do echo "  고친 관리 파일(보관되고 더는 적용되지 않는다): $1/$path"; done
  while IFS=$'\t' read -r _ path _; do echo "  만든다: $1/$path"; done < "$MIGRATE_TMP/new"
  grep -qE "$PROJECT_IGNORE_RE" "$1/.gitignore" 2>/dev/null || echo "  한 줄 더한다(.agent-work/): $1/.gitignore"
  while IFS=$'\t' read -r class path; do [ "$class" != user ] || echo "  그대로 둔다: $1/$path"; done < "$MIGRATE_TMP/classes"
  while read -r _ path _; do _migrate_gone "$1" "$path" || echo "  그대로 둔다: $1/$path"; done < <(_project_templates "$2/templates/project")
}

# ---------- 저널 ----------
_migrate_owner_alive() { # project → 저널을 쓴 프로세스가 아직 살아 있으면 0
  local pid start
  { IFS= read -r pid; IFS= read -r start; } < <(jq -r '.owner.pid, .owner.start' "$1/$MIGRATE_JOURNAL" 2>/dev/null)
  [ -n "${pid:-}" ] && [ -n "${start:-}" ] && [ "$(_store_process_start "$pid")" = "$start" ]
}

_migrate_clean() { # project 놓을-파일-목록(한 줄에 하나) [archive] — 스테이징에 남은 사본과, 스테이징·archive 의 빈 디렉터리를 지운다
  local path dir
  while IFS= read -r path; do [ -z "$path" ] || rm -f "$1/$MIGRATE_STAGING/new/$path"; done <<< "$2"
  rm -f "$1/$MIGRATE_STAGING/manifest.json" "$1/$MIGRATE_STAGING/owner"
  for dir in "$1/$MIGRATE_STAGING" ${3:+"$1/$3"}; do [ ! -d "$dir" ] || find "$dir" -depth -type d -exec rmdir {} \; 2>/dev/null; done
  for dir in "$MIGRATE_ARCHIVES" .agent-work/archive .agent-work; do [ ! -d "$1/$dir" ] || rmdir "$1/$dir" 2>/dev/null || break; done
  return 0
}

_migrate_stage() { # project version-dir — 놓을 파일을 스테이징에 완성한다. 스테이징 디렉터리가 동시에 도는 이관 사이의 잠금이기도 하다
  local staging="$1/$MIGRATE_STAGING" source path mode start
  start="$(_store_process_start "$$")"
  mkdir -p "$1/.agent-work" || return 1
  if ! mkdir "$staging" 2>/dev/null; then
    # 저널 없이 남은 스테이징은 아무것도 옮기기 전에 끝난 이관의 것이다 — 사본뿐이다
    _store_owner_gone "$staging/owner" && rm -rf "$staging" && mkdir "$staging" || { MIGRATE_DETAIL="다른 init 이 이 프로젝트를 이관하는 중이다(그런 프로세스가 없으면 $staging 을 지운다)"; return 2; }
  fi
  printf '%s\n%s\n' "$$" "$start" > "$staging/owner" || return 1
  while IFS=$'\t' read -r source path mode; do
    mkdir -p "$staging/new/${path%/*}" && cat "$source" > "$staging/new/$path" && chmod "$mode" "$staging/new/$path" || return 1
  done < <(awk -F'\t' '$2 !~ /\// { $2 = "./" $2 } { print $1 "\t" $2 "\t" $3 }' "$MIGRATE_TMP/new")
  jq -Rn --arg project "$1" --arg runtime "$(basename "$2")" --arg now "$(date '+%FT%T%z')" --rawfile units "$MIGRATE_TMP/units" --rawfile created "$MIGRATE_TMP/new" \
    '{version: 1, project: $project, runtime: $runtime, created_at: $now, moved: ($units | split("\n") | map(select(. != ""))),
      created: ($created | split("\n") | map(select(. != "") | split("\t")[1])), files: [inputs | split("\t") | {class: .[0], path: .[1]}]}' "$MIGRATE_TMP/classes" > "$staging/manifest.json"
}

_migrate_open() { # project version-dir archive — 되돌리기에 필요한 모든 rename 과 놓을 파일의 내용 해시(되돌릴 때 사용자가 고친 파일을 알아본다)를 먼저 적는다
  local path sha
  while IFS=$'\t' read -r _ path _; do
    sha="$(_runtime_artifact_sha256 "$1/$MIGRATE_STAGING/new/$path")" && [ -n "$sha" ] || return 1
    printf '%s\t%s\n' "$path" "$sha"
  done < "$MIGRATE_TMP/new" > "$MIGRATE_TMP/hashes" || return 1
  _migrate_steps "$1" "$3" | jq -Rn --arg runtime "$(basename "$2")" --arg archive "$3" --arg pid "$$" --arg start "$(_store_process_start "$$")" --arg now "$(date '+%FT%T%z')" \
      --rawfile created "$MIGRATE_TMP/new" --rawfile hashes "$MIGRATE_TMP/hashes" \
      '{version: 1, state: "OPEN", runtime: $runtime, started_at: $now, owner: {pid: $pid, start: $start}, archive: $archive,
        created: ($created | split("\n") | map(select(. != "") | split("\t")[1])),
        hashes: ($hashes | split("\n") | map(select(. != "") | split("\t") | {key: .[0], value: .[1]}) | from_entries),
        steps: [inputs | split("\t") | {op: .[0], from: .[1], to: .[2]}]}' > "$MIGRATE_TMP/journal" \
    && _store_write "$1/$MIGRATE_JOURNAL" 644 < "$MIGRATE_TMP/journal"
}

_migrate_apply() { # project — 저널의 rename 을 차례로 한다. 실패하면 1(MIGRATE_DETAIL)
  local from to number=0
  while IFS=$'\t' read -r from to; do
    number=$((number + 1))
    ! _migrate_exists "$1/$to" && mkdir -p "$1/$(dirname "$to")" && mv "$1/$from" "$1/$to" || { MIGRATE_DETAIL="옮기지 못했다: $1/$from → $1/$to"; return 1; }
    _store_step "migrate-step-$number" || { MIGRATE_DETAIL="단계 $number 뒤에 실패했다"; return 1; }
  done < <(jq -r '.steps[] | [.from, .to] | @tsv' "$1/$MIGRATE_JOURNAL")
}

_migrate_placed_intact() { # project 놓은-자리 hashes("<경로>\t<sha256>" 줄) → 0 이면 그 자리에 이관이 놓은 파일만, 놓은 내용 그대로 있다. 아니면 1(MIGRATE_DETAIL)
  local path files want
  if [ -d "$1/$2" ]; then files="$(cd "$1" && find "$2" ! -type d)" || return 1; else files="$2"; fi
  while IFS= read -r path; do
    [ -n "$path" ] || continue
    want="$(P="$path" awk -F'\t' '$1 == ENVIRON["P"] { print $2; exit }' <<< "$3")"
    if [ -z "$want" ]; then
      [ -d "$1/$2" ] || continue   # 보관 위치의 manifest 처럼 사용자에게 놓지 않은 파일이다
      MIGRATE_DETAIL="이관이 만들지 않은 파일이 있다 — 다른 곳으로 옮긴 뒤 다시 실행한다: $1/$path"; return 1
    fi
    [ "$(_runtime_artifact_sha256 "$1/$path" 2>/dev/null)" = "$want" ] \
      || { MIGRATE_DETAIL="이관이 놓은 뒤에 고친 파일이 있다(되돌리면 그 변경이 지워진다) — 고친 파일을 다른 곳으로 옮긴 뒤 다시 실행한다: $1/$path"; return 1; }
  done <<< "$files"
}

_migrate_reverse() { # project [check] — 저널을 거꾸로 되풀이해 종전 설치로 되돌린다. 어느 단계에서 끊겼든 다시 실행할 수 있다. 막히면 1(MIGRATE_DETAIL). check 는 처음 옮기기 전까지만 같은 판정을 하고 멈춘다
  local journal="$1/$MIGRATE_JOURNAL" op from to created archive hashes check="${2:-}"
  created="$(jq -r '.created[]' "$journal")" && archive="$(jq -r '.archive' "$journal")" && hashes="$(jq -r '.hashes | to_entries[] | "\(.key)\t\(.value)"' "$journal")" \
    || { MIGRATE_DETAIL="저널을 읽을 수 없다: $journal"; return 1; }
  while IFS=$'\t' read -r op from to; do
    if _migrate_exists "$1/$from"; then
      [ "$op" = place ] || ! _migrate_exists "$1/$to" || { MIGRATE_DETAIL="옛 파일이 있던 자리에 다른 것이 생겼다: $1/$from (옛 파일: $1/$to)"; return 1; }
      continue   # 하지 않았거나 이미 되돌린 단계다
    fi
    if [ "$op" = place ]; then
      _migrate_exists "$1/$to" || continue   # 놓은 것을 사용자가 치웠다 — 되돌릴 것이 없다
      # 스테이징으로 옮긴 것은 지워진다 — 남의 파일이나 놓은 뒤에 고친 파일은 옮기지 않는다
      _migrate_placed_intact "$1" "$to" "$hashes" || return 1
    fi
    [ -z "$check" ] || return 0
    mv "$1/$to" "$1/$from" || { MIGRATE_DETAIL="되돌리지 못했다: $1/$to → $1/$from"; return 1; }
  done < <(jq -r '.steps | reverse[] | [.op, .from, .to] | @tsv' "$journal")
  [ -z "$check" ] || return 0
  # 저널이 먼저 사라져야 한다 — 스테이징부터 지우다 끊기면 다음 복구가 되돌린 파일을 놓은 파일로 본다
  rm -f "$journal" || { MIGRATE_DETAIL="저널을 지우지 못했다: $journal"; return 1; }
  _migrate_clean "$1" "$created" "$archive"
}

_migrate_close() { # project — 검사까지 끝난 이관의 마지막 단계
  local archive created
  archive="$(jq -r .archive "$1/$MIGRATE_JOURNAL")" && created="$(jq -r '.created[]' "$1/$MIGRATE_JOURNAL")" && mv "$1/$MIGRATE_JOURNAL" "$1/$archive/migration.json" || return 1
  _migrate_clean "$1" "$created"
}

migrate_recover() { # project — 열린 저널이 있으면 종전 설치로 되돌리거나(검사 전) 마지막 단계를 마친다(검사 뒤). 실패하면 exit 1
  local journal="$1/$MIGRATE_JOURNAL"
  _migrate_exists "$journal" || return 0
  # 저널은 이관 잠금을 쥔 채 읽는다(project_init 이 잡았으면 그대로 쓴다) — 잡는 사이 다른 init 이 복구를 마쳤을 수 있다
  migrate_lock "$1"
  _migrate_exists "$journal" || return 0
  jq -e '.version == 1 and (.state == "OPEN" or .state == "CHECKED") and (.steps | type) == "array" and (.archive | type) == "string" and (.hashes | type) == "object"' "$journal" >/dev/null 2>&1 \
    || store_fail "MIGRATION_INTERRUPTED: 이관 저널을 읽을 수 없다: $journal — 아무것도 바꾸지 않았다. 옛 파일은 $1/$MIGRATE_ARCHIVES/ 아래에 있다"
  ! _migrate_owner_alive "$1" || store_fail "다른 init 이 이 프로젝트를 이관하는 중이다(pid $(jq -r .owner.pid "$journal")) — 끝난 뒤 다시 실행한다"
  # 처음 옮길 단계 전에 막히면 러너 잠금을 만들지 않고 멈춘다 — 잠금은 작업 디렉터리를 바꾼다. 잠금을 쥔 뒤에 같은 판정을 다시 한다
  [ "$(jq -r .state "$journal")" = CHECKED ] || _migrate_reverse "$1" check || store_fail "MIGRATION_INTERRUPTED: 중단된 이관을 되돌리지 못했다: $MIGRATE_DETAIL"
  _migrate_recover_lock "$1"
  if [ "$(jq -r .state "$journal")" = CHECKED ]; then
    _migrate_close "$1" || store_fail "MIGRATION_INTERRUPTED: 검사까지 끝난 이관을 닫지 못했다: $journal"
    echo "[migrate] 중단됐던 이관의 마지막 단계를 마쳤다: $1"
  else
    _migrate_reverse "$1" || store_fail "MIGRATION_INTERRUPTED: 중단된 이관을 되돌리지 못했다: $MIGRATE_DETAIL"
    echo "[migrate] 중단됐던 이관을 되돌려 종전 설치를 복원했다: $1"
  fi
  _migrate_recover_unlock
}

# ---------- 최종 검사 ----------
_migrate_check() { # project version-dir 종전-설정-값(비교할 것이 없으면 빈 값) → 모델 호출 없는 검사. 실패하면 1(MIGRATE_DETAIL)
  local project="$1" version="$2" config path template="$2/templates/project" payload want got id="feature-skill-migration-check" expected="$MIGRATE_TMP/expected"
  local clean=(-u FEATURE_PROJECT_ROOT -u FEATURE_ORIGIN_ROOT -u CLAUDE_PID -u BASH_ENV -u ENV "CLAUDE_PROJECT_DIR=$1" "FEATURE_NATIVE_HOOK_TRACE_DIR=$MIGRATE_TMP")
  config="$(_project_config "$project")"
  [ -z "$3" ] || ! _migrate_settings_differ "$3" "$(_migrate_settings "$config" "$version" "$project")" || { MIGRATE_DETAIL="설정의 값이 새 위치에서 다르다:"$'\n'"$MIGRATE_DETAIL"; return 1; }

  path="$(_project_copy_files "$project")"
  [ -z "$path" ] || { MIGRATE_DETAIL="프로젝트 사본의 파일이 남아 있다: $(echo $path)"; return 1; }
  for path in feature feature-patch; do
    grep -qs "^$STORE_ENTRY_MARKER" "${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/$path/SKILL.md" \
      || { MIGRATE_DETAIL="공용 /$path 진입 문서가 설치돼 있지 않다: ${CLAUDE_CONFIG_DIR:-$HOME/.claude}/skills/$path — feature-skill update --replace-entry 를 먼저 실행한다"; return 1; }
  done
  for path in $PROJECT_DELEGATORS; do
    [ "$(_project_delegator_state "$project/$path" "$template/delegator.sh")" = ok ] || { MIGRATE_DETAIL="위임 파일이 준비되지 않았다: $project/$path"; return 1; }
  done

  # 피처 요청이 아닌 역할 Agent 호출은 기본 버전의 훅이 거부한다 — 그 답이 위임 파일을 거쳐 그대로 돌아오는지 본다
  payload='{"hook_event_name":"PreToolUse","tool_name":"Agent","tool_input":{"subagent_type":"feature-worker","prompt":"migration check"}}'
  want="$(cd "$project" && env "${clean[@]}" bash "$version/hooks/feature_native_agent.sh" <<< "$payload" 2>/dev/null)"
  got="$(cd "$project" && env "${clean[@]}" "$project/.claude/hooks/feature_native_agent.sh" <<< "$payload" 2>/dev/null)"
  [ -n "$want" ] && [ "$got" = "$want" ] || { MIGRATE_DETAIL="훅 위임이 런타임 $version 에 닿지 않는다(FEATURE_SKILL_HOME 을 쓴다면 Claude Code 의 환경에도 있어야 한다)"; return 1; }

  mkdir -p "$expected" && got="$(_project_expected_definitions "$project" "$version" "$expected")" || { MIGRATE_DETAIL="agent 정의를 계산하지 못했다: ${got:-}"; return 1; }
  for path in "$expected"/*.md; do
    [ ! -f "$path" ] || cmp -s "$path" "$project/.claude/agents/${path##*/}" || { MIGRATE_DETAIL="agent 정의가 없거나 다르다: $project/.claude/agents/${path##*/}"; return 1; }
  done

  # 없는 피처의 읽기 전용 조회 — 러너가 설정을 읽고 경로를 정한 뒤 그 경로를 알리고 멈춘다. 필수 설정이 빈 프로젝트는 종전에도 러너가 시작하지 않았다: 채울 파일을 알리면 된다
  want="$(feature_worktree_path "$id" "$(cd "$project" && feature_main_root)")"
  got="$(_project_settings "$config" "$project" "$version" 2>/dev/null)" && [ "$(jq '.missing | length' <<< "$got")" = 0 ] || want="$config"
  got="$(cd "$project" && env "${clean[@]}" bash "$version/scripts/feature-run.sh" --feature "$id" --contract-show 2>&1 </dev/null)"
  case "$got" in *"$want"*) ;; *) MIGRATE_DETAIL="러너가 이 프로젝트의 경로를 알리지 못했다: $(tail -3 <<< "$got")"; return 1 ;; esac
}

# ---------- 이관 ----------
_migrate_failed() { # project — 저널을 쓴 뒤의 실패(MIGRATE_DETAIL). 종전 설치로 되돌리고 exit 1
  local reason="$MIGRATE_DETAIL"
  _migrate_reverse "$1" \
    || store_fail "이관하지 못했고($reason) 되돌리지도 못했다: $MIGRATE_DETAIL — 원인을 고친 뒤 feature-skill init 을 다시 실행하면 저널($1/$MIGRATE_JOURNAL)로 이어서 되돌린다"
  store_fail "이관하지 못했다: $reason — 종전 설치로 되돌렸다. 종전 설치는 그대로 쓸 수 있다"
}

migrate_run() { # project version-dir plan replace-modified — 종전 설치가 있는 프로젝트를 옮긴다. 보류 exit 2, 거부·실패 exit 1(둘 다 종전 설치 그대로)
  local project="$1" version="$2" holding lines rc=0 before="" after config archive path
  # 계획(--plan)이 아니면 조사부터 이관 잠금 안에서 한다(project_init 이 잡았으면 그대로 쓴다)
  [ -n "$3" ] || migrate_lock "$project"
  MIGRATE_TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-skill-migrate-XXXXXX")" && MIGRATE_TMP="$(cd "$MIGRATE_TMP" && pwd -P)" || store_fail "임시 디렉터리를 만들지 못했다 — 아무것도 바꾸지 않았다"
  trap '_migrate_release; _migrate_mutex_release; rm -rf "$MIGRATE_TMP"' EXIT
  for path in $MIGRATE_ROOTS; do
    [ ! -L "$project/$path" ] || store_fail "스킬 디렉터리가 링크다: $project/$path — 다른 곳의 파일은 옮기지 않는다. 링크를 직접 정리한 뒤 다시 실행한다. 아무것도 바꾸지 않았다"
  done

  # 런타임 코드가 섞인 설정은 WORK_DIR 을 알아내려고도 실행하지 않는다
  if [ -f "$project/$MIGRATE_OLD_CONFIG" ]; then
    source "$version/scripts/lib/config-layout.sh"
    lines="$(feature_config_runtime_lines "$project/$MIGRATE_OLD_CONFIG")" || rc=$?
    [ "$rc" != 1 ] || { printf '%s\n' "$lines" | sed -n '1,20p' | sed 's/^/         /' >&2
      store_fail "$project/$MIGRATE_OLD_CONFIG 에 런타임 소유 줄이 있다(위 줄번호) — config.sh 는 사용자 설정 전용이다. 그 줄(런타임 함수·버전 상수·경로 대입)을 지운 뒤 다시 실행한다. 이 파일의 코드는 실행하지 않았고 아무것도 바꾸지 않았다"; }
    [ "$rc" = 0 ] || store_fail "설정 파일을 읽을 수 없다: $project/$MIGRATE_OLD_CONFIG — 아무것도 바꾸지 않았다"
  fi

  holding="$(migrate_examine "$project")" || _migrate_hold "$project" ""
  [ -z "$holding" ] || _migrate_hold "$project" "$holding"
  cp "$MIGRATE_TMP/worktrees" "$MIGRATE_TMP/worktrees.examined" || store_fail "임시 디렉터리에 쓰지 못했다 — 아무것도 바꾸지 않았다"

  for path in $MIGRATE_OLD_CONFIG .claude/skills/feature-patch/SKILL.md .claude/hooks/hook.sh .claude/agents/definition.md .codex/hooks/guard.sh "$PROJECT_CONFIG" "$MIGRATE_JOURNAL"; do
    _project_check_inside "$project" "$path"
  done
  migrate_classify "$project" "$version" > "$MIGRATE_TMP/classes" || store_fail "종전 설치의 파일을 분류하지 못했다: $project — 아무것도 바꾸지 않았다"
  _migrate_units < "$MIGRATE_TMP/classes" > "$MIGRATE_TMP/units"
  lines="$(sed -n "s/^modified$(printf '\t')//p" "$MIGRATE_TMP/classes")"
  if [ -n "$lines" ] && [ -z "$4" ]; then
    echo "[FAIL] 배포된 내용과 다른 관리 파일이 있다 — 이관하면 그 변경은 더는 적용되지 않는다. 아무것도 바꾸지 않았다:" >&2
    while IFS= read -r path; do echo "         $project/$path" >&2; done <<< "$lines"
    store_fail "이 파일들을 $project/$MIGRATE_ARCHIVES/ 아래로 옮기고 이관하려면: feature-skill init --replace-modified '$project'"
  fi

  config="$(_migrate_source_config "$project" "$version")"
  # 종전 설정이 적용되는 때(그 설정을 읽는 사본의 로더가 있거나, 이관 뒤에도 읽을 설정이 그 파일일 때)만 비교한다 — 공용이 된 프로젝트에 남은 옛 파일은 이미 적용되지 않는다
  if [ -f "$project/$MIGRATE_OLD_CONFIG" ] && { [ "$config" = "$project/$MIGRATE_OLD_CONFIG" ] || [ -f "$project/.claude/skills/feature/scripts/lib/bootstrap.sh" ]; }; then
    before="$(_migrate_settings "$project/$MIGRATE_OLD_CONFIG" "$project/.claude/skills/feature" "$project")"
    if [ "$config" = "$project/$MIGRATE_OLD_CONFIG" ]; then
      # 새 위치의 파일은 아직 없다 — 같은 모양의 임시 프로젝트에 둔 사본을 읽고, 값에 든 그 위치를 프로젝트로 바꿔 비교한다
      mkdir -p "$MIGRATE_TMP/trial/.claude/feature" && git init -q "$MIGRATE_TMP/trial" && cat "$config" > "$MIGRATE_TMP/trial/$PROJECT_CONFIG" || store_fail "설정을 비교할 임시 프로젝트를 만들지 못했다 — 아무것도 바꾸지 않았다"
      after="$(_migrate_settings "$MIGRATE_TMP/trial/$PROJECT_CONFIG" "$version" "$project" | _migrate_replace "$MIGRATE_TMP/trial" "$project")"
    else
      after="$(_migrate_settings "$config" "$version" "$project")"   # 새 위치에 이미 있는 파일이 이관 뒤에 적용된다 — 종전에 적용되던 값과 같아야 한다
    fi
    ! _migrate_settings_differ "$before" "$after" \
      || store_fail "설정의 값이 새 위치($project/$PROJECT_CONFIG)에서 달라진다 — 파일 위치나 런타임 디렉터리에서 계산하는 값을 \$PROJECT_ROOT 기준이나 고정 값으로 바꾸거나, 새 위치에 이미 있는 설정을 종전 $MIGRATE_OLD_CONFIG 의 값과 맞춘 뒤 다시 실행한다. 아무것도 바꾸지 않았다:"$'\n'"$MIGRATE_DETAIL"
  fi
  _migrate_definitions "$project" "$version" "$config" || store_fail "이관 뒤의 agent 정의를 계산하지 못했다: $MIGRATE_DETAIL — 아무것도 바꾸지 않았다"

  _migrate_new_files "$project" "$version" "$config" > "$MIGRATE_TMP/new"
  archive="$MIGRATE_ARCHIVES/$(date +%Y%m%d-%H%M%S)-$$"
  _migrate_print_plan "$project" "$version" "$archive"
  [ -z "$3" ] || return 0

  # 조사와 잠금 사이에 종전 러너가 시작했을 수 있다 — 잠금을 쥔 채 다시 조사한다. 여기까지의 거부와 계획은 프로젝트에 아무것도 쓰지 않는다
  _store_step migrate-examined
  if ! _migrate_claim; then
    _migrate_release
    holding="$(migrate_examine "$project")" || _migrate_hold "$project" ""
    [ -z "$holding" ] || _migrate_hold "$project" "$holding"
    store_fail "$MIGRATE_DETAIL — 그 잠금의 러너가 끝난 뒤 다시 실행한다. 아무것도 바꾸지 않았다"
  fi
  _store_step migrate-locked
  holding="$(migrate_examine "$project")" || _migrate_hold "$project" ""
  [ -z "$holding" ] || _migrate_hold "$project" "$holding"
  # 잠근 것은 첫 조사의 작업 디렉터리다 — 그 뒤에 생긴 worktree 는 잠그지 못했고 아직 상태가 없을 수 있다. 상태가 없어도 미룬다
  if ! _migrate_trees_same "$project"; then
    { echo "[HOLD] MIGRATION_HELD: 종전 설치의 이관을 미룬다 — ${MIGRATE_DETAIL}. 아무것도 바꾸지 않았다"
      echo "  그 피처를 종전 설치로 마치거나 worktree 를 지운 뒤(git worktree remove <경로>) feature-skill init 을 다시 실행한다. 이 보류를 건너뛰는 옵션은 없다."; } >&2
    exit 2
  fi

  _migrate_stage "$project" "$version" || { rc=$?
    [ "$rc" = 2 ] || _migrate_clean "$project" "$(cut -f2 "$MIGRATE_TMP/new")"
    store_fail "새 파일을 준비하지 못했다: ${MIGRATE_DETAIL:-$project/$MIGRATE_STAGING 에 쓰지 못했다} — 종전 설치는 그대로다"; }
  _store_step migrate-stage && _migrate_open "$project" "$version" "$archive" \
    || { _migrate_clean "$project" "$(cut -f2 "$MIGRATE_TMP/new")"; store_fail "이관 저널을 쓰지 못했다: $project/$MIGRATE_JOURNAL — 종전 설치는 그대로다"; }
  MIGRATE_DETAIL="저널을 쓴 뒤에 실패했다"
  _store_step migrate-journal && _migrate_apply "$project" && _migrate_check "$project" "$version" "$before" && _migrate_trees_same "$project" || _migrate_failed "$project"
  MIGRATE_DETAIL="검사를 마친 사실을 저널에 적지 못했다"
  _store_step migrate-check && jq '.state = "CHECKED"' "$project/$MIGRATE_JOURNAL" > "$MIGRATE_TMP/journal" && _store_write "$project/$MIGRATE_JOURNAL" 644 < "$MIGRATE_TMP/journal" \
    || _migrate_failed "$project"
  _store_step migrate-checked && _migrate_close "$project" \
    || store_fail "이관과 검사는 끝났지만 저널을 닫지 못했다: $project/$MIGRATE_JOURNAL — feature-skill init 을 다시 실행하면 마무리한다"
  echo "[OK] 이관을 마쳤다: $project — 옛 파일은 $project/$archive 에 있다"
  [ -z "$before" ] || echo "     이제 읽는 설정 파일은 $project/$PROJECT_CONFIG 다. 종전 $project/$MIGRATE_OLD_CONFIG 는 그대로 두었지만 더는 읽지 않는다"
  echo "     git 이 추적하던 파일의 이동·추가는 작업 트리 변경으로만 남는다 — 확인한 뒤 직접 커밋한다"
}
