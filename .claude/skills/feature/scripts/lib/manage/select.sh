#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/manage/select.sh — 피처·worktree·archive·프로젝트에서 실행할 런타임 디렉터리 하나를 고른다. 피처를 버전에 대응시키는 곳은 여기뿐이다
# scripts/feature-skill.sh 만 source 한다(lib/binding.sh·manage/store.sh 뒤에). 정의뿐이고, 읽기만 한다.
# worktree 이름·경로와 archive 찾기는 이 버전의 scripts/feature-worktree.sh 를 쓴다(러너와 같은 환경 변수를 따른다).
#   이관 저널(manage/migrate.sh)이 열려 있는 프로젝트에서는 아무것도 고르지 않는다 — 종전 설치와 공용 배치 가운데 어느 쪽도 완전하지 않다.
#   기존 worktree → 그 결속. worktree 가 없으면 끝난 피처를 읽는 동작만 마지막 archive 의 결속. 그 밖(새 피처·피처 없는 명령)은 기본 버전.
# 실패는 exit 1 이고 다른 버전으로 대신하지 않는다: RUNTIME_BINDING_INVALID · RUNTIME_BINDING_MISSING · RUNTIME_VERSION_MISSING · RUNTIME_VERSION_INVALID · PROJECT_PATH_INVALID · MIGRATION_INTERRUPTED
# =============================================================
_select_work_dir() { # config-file project-root → stdout: 프로젝트 설정의 WORK_DIR. 설정은 별도 bash 에서만 평가한다
  local value
  # 러너는 같은 환경에서 설정을 읽는다 — 호출 쪽의 WORK_DIR 은 지우지 않는다
  value="$(cd "$2" && env -u BASH_ENV -u ENV bash -c 'set -e; PROJECT_ROOT="$2"; FEATURE_SKILL_DIR="$3"; source "$1" >/dev/null; printf "%s" "${WORK_DIR:-}"' _ "$1" "$2" "$FEATURE_SKILL_DIR" </dev/null)" || return 1
  printf '%s\n' "${value:-.agent-work}"
}

_select_archive() { # config-file root id archive-dir action → stdout: 그 피처의 archive 디렉터리(없으면 빈 값). 1 설정 평가 실패 / 3 patch 의 기록을 정할 수 없음(까닭은 stderr)
  local WORK_DIR record rc=0
  if [ -n "$4" ]; then printf '%s\n' "$4"; return 0; fi
  WORK_DIR="$(_select_work_dir "$1" "$2")" || return 1
  if [ "$5" = feature-patch ]; then
    record="$(cd "$2" && feature_finalize_select_record "$3")" || rc=$?
    case "$rc" in 0) dirname "$record" ;; 2) ;; *) return 3 ;; esac
    return 0
  fi
  ! record="$(feature_finalize_latest_record "$2" "$3")" || dirname "$record"
}

_select_bound() { # BINDING_JSON 의 버전 → SELECT_VERSION SELECT_DIR
  local commit
  SELECT_VERSION="$(jq -r .runtime_id <<< "$BINDING_JSON")"; commit="$(jq -r .commit <<< "$BINDING_JSON")"
  SELECT_DIR="$(cd "$STORE_HOME/versions/$SELECT_VERSION" 2>/dev/null && pwd -P)" \
    || store_fail "RUNTIME_VERSION_MISSING: 결속된 런타임 $SELECT_VERSION 이 설치돼 있지 않다($BINDING_SOURCE, 저장소 $STORE_HOME) — 같은 버전을 다시 설치한다: '$STORE_HOME/bin/feature-skill' update $commit (기본 버전도 그 버전으로 바뀐다 — 설치한 뒤 rollback 으로 되돌린다)"
  [ "$(_runtime_artifact_sha256 "$SELECT_DIR/release-manifest.json" 2>/dev/null)" = "$(jq -r .manifest_sha256 <<< "$BINDING_JSON")" ] \
    || store_fail "RUNTIME_VERSION_INVALID: manifest: $SELECT_DIR/release-manifest.json 의 해시가 결속($BINDING_SOURCE)과 다르다 — 다른 내용으로 이어 가지 않는다"
}

select_runtime() { # [--feature id] [--branch b] [--worktree d] [--action a] [--archive-dir d] → SELECT_DIR(물리 경로) SELECT_LAYOUT SELECT_VERSION
  local id="" branch="" worktree="" action="" archive="" top main tree origin root config="" work_dir state rc=0
  while [ "$#" -gt 0 ]; do
    case "$1" in
      --feature) id="$2" ;;
      --branch) branch="$2" ;;
      --worktree) worktree="$2" ;;
      --action) action="$2" ;;
      --archive-dir) archive="$2" ;;
    esac
    shift 2
  done
  source "$FEATURE_SKILL_DIR/scripts/feature-worktree.sh"

  if [ -n "${FEATURE_PROJECT_ROOT:-}" ]; then
    top="$(_feature_paths_explicit_root FEATURE_PROJECT_ROOT "$FEATURE_PROJECT_ROOT" 2>&1)" || feature_paths_fail "$top"
  else
    top="$(_feature_paths_top .)" || feature_paths_fail "현재 디렉터리($PWD)가 git working tree 안이 아니다 — 프로젝트(피처 worktree) 안에서 실행하거나 FEATURE_PROJECT_ROOT 로 지정한다"
  fi
  main="$(cd "$top" && feature_main_root)" || feature_paths_fail "$top 의 main working tree 를 찾을 수 없다"
  tree="$top"
  if [ -n "$worktree" ]; then case "$worktree" in /*) tree="$worktree" ;; *) tree="$PWD/$worktree" ;; esac
  elif [ -n "$id" ]; then
    feature_id_valid "$id" || store_fail "--feature 식별자는 영숫자로 시작하고 [A-Za-z0-9._-] 만 허용: '$id'"
    tree="$(feature_worktree_path "$id" "$main")"
  fi
  BINDING_JSON=""
  if [ -d "$tree" ]; then
    [ "$(_feature_paths_common_dir "$tree")" = "$(_feature_paths_common_dir "$top")" ] || feature_paths_fail "작업 트리($tree)와 현재 저장소($top)가 같은 저장소가 아니다"
    [ -z "$branch" ] || feature_worktree_check_existing "$tree" "$branch" "$main" || exit 1
    binding_read "$tree" || { binding_invalid_message; exit 1; }
  fi

  # 프로젝트의 배치: 피처 worktree 안이면 그 원본을, 원본에 없으면 main working tree 를 본다(lib/paths.sh 의 설정 파일 찾기와 같은 순서)
  origin="${FEATURE_ORIGIN_ROOT:-}"
  [ -n "$origin" ] || origin="$(_feature_paths_recorded "$top/.agent-work/runtime.json" origin_root)" || feature_paths_fail "원본 기록을 읽을 수 없다: $top/.agent-work/runtime.json"
  [ -n "$origin" ] || origin="$(_feature_paths_recorded "$top/.agent-work/feature.json" source_root)" || feature_paths_fail "원본 기록을 읽을 수 없다: $top/.agent-work/feature.json"
  origin="${origin:-$top}"
  for root in "$origin" "$main"; do
    [ ! -e "$root/$MIGRATE_JOURNAL" ] || store_fail "MIGRATION_INTERRUPTED: 종전 설치의 이관이 끝나지 않았다: $root/$MIGRATE_JOURNAL — 피처를 시작하지 않는다. 먼저 feature-skill init '$root' 을 실행해 되돌리거나 마무리한다"
    [ -n "$config" ] || [ ! -f "$root/.claude/feature/config.sh" ] || config="$root/.claude/feature/config.sh"
  done
  # 사본의 러너가 있는 동안은 새 설정 경로가 이미 있어도 종전 설치다(이관이 끝나야 호환 진입점으로 바뀐다). 호환 진입점을 러너로 고르면 그 파일이 다시 이 명령을 불러 끝나지 않는다
  for root in "$origin" "$main"; do
    _project_entry_is_copy "$root/.claude/skills/feature/scripts/feature-run.sh" || continue
    SELECT_DIR="$(cd "$root/.claude/skills/feature" && pwd -P)"; SELECT_LAYOUT=embedded; SELECT_VERSION=embedded
    return 0
  done
  if [ -z "$config" ]; then
    feature_paths_fail "프로젝트 설정이 없다: $origin/.claude/feature/config.sh — 이 프로젝트에서 feature-skill init 을 먼저 실행한다"
  fi

  SELECT_LAYOUT=shared
  # 진행 상태와 feature.json 은 프로젝트 설정의 WORK_DIR 아래에도 있다 — 설정은 별도 bash 에서만 평가한다
  # 피처나 worktree 를 지정하지 않은 명령은 어느 working tree 에서든 설정을 평가하지 않는다
  if [ -n "$id" ] || [ -n "$worktree" ]; then
    work_dir="$(_select_work_dir "$config" "$origin")" || store_fail "프로젝트 설정에서 WORK_DIR 을 평가하지 못했다(위 오류 참고): $config"
    state="$work_dir"; case "$state" in /*) ;; *) state="$top/$state" ;; esac
    # 피처 worktree 안에서 시작한 동작은 그 worktree 의 결속을 쓴다 — 지정한 경로·브랜치로 만든 worktree 는 관례 경로에 없다
    if [ -n "$id" ] && [ -z "$worktree" ] && [ "$tree" != "$top" ] && [ "$(_feature_paths_recorded "$state/feature.json" feature 2>/dev/null)" = "$id" ]; then
      tree="$top"
      [ -z "$branch" ] || feature_worktree_check_existing "$tree" "$branch" "$main" || exit 1
      binding_read "$tree" || { binding_invalid_message; exit 1; }
    fi
  fi
  if [ -d "$tree" ]; then
    # 피처의 작업 트리일 때만 — 피처를 지정하지 않은 원본의 명령은 기본 버전을 쓴다
    state="${work_dir:-.agent-work}"; case "$state" in /*) ;; *) state="$tree/$state" ;; esac
    if [ -z "$BINDING_JSON" ] && { [ "$tree" != "$top" ] || [ -f "$tree/.agent-work/feature.json" ] || [ -f "$state/feature.json" ]; }; then
      if WORK_DIR="${work_dir:-.agent-work}" binding_started "$tree"; then binding_missing_message "$tree"; exit 1; fi
    fi
  elif [ -n "$id" ]; then
    case "$action" in
      finalize|apply-unapproved|finalize-diagnose|cost-report|feature-patch)
        root="$origin"; [ "$action" != feature-patch ] || root="$top"   # 각 명령이 archive 를 찾는 곳. patch 는 실행한 working tree 를 기준으로 원본을 고른다
        archive="$(_select_archive "$config" "$root" "$id" "$archive" "$action")" || rc=$?
        [ "$rc" != 3 ] || exit 1
        [ "$rc" = 0 ] || store_fail "프로젝트 설정에서 WORK_DIR 을 평가하지 못했다(위 오류 참고): $config"
        if [ -n "$archive" ]; then
          binding_read "$archive" || { binding_invalid_message; exit 1; }
          [ -n "$BINDING_JSON" ] || echo "[INFO] 이 archive 에는 런타임 결속이 없다(프로젝트 사본이 만든 기록) — 기본 버전으로 읽는다: $archive" >&2
        fi ;;
    esac
  fi
  if [ -n "$BINDING_JSON" ]; then _select_bound; return 0; fi
  SELECT_DIR="$(store_current)" || store_fail "기본 버전이 없다: $STORE_HOME/current — feature-skill update 를 먼저 실행한다"
  SELECT_VERSION="$(basename "$SELECT_DIR")"
}
