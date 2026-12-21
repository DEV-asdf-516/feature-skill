#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/manage/watch.sh — feature-skill watch: Feature Watch 앱을 열거나, 같은 관찰(feature-watch-core)의 스냅숏을 출력하거나, 사용자가 정한 WORK_DIR 을 기록한다
# scripts/feature-skill.sh 만 source 한다(lib/paths.sh·lib/runtime-artifact.sh 뒤에). 정의뿐이다.
# 관찰·등록 기록은 런타임 실행 파일 feature-watch 만 안다 — 이 파일은 고르고 넘기기만 한다. 프로젝트 설정을 읽거나 피처를 실행하지 않는다.
# 스킬 디렉터리 옆에는 아무것도 쓰지 않는다: 공용 버전은 제자리 검증(runtime_artifact_verify)만 하고, 프로젝트 사본은 검증하지 않고 bin/ 을 바로 실행한다
#   (사본의 검증은 프로젝트 안에 .runtime-gen-* 사본을 만든다 — manage_verify_selected 와 같은 공용 전용 검증이다).
# =============================================================
MANAGE_WATCH_BUNDLE_ID="dev.feature-skill.watch"

_manage_watch_bin() { # → stdout: 실행할 feature-watch. 공용 버전이 검증에 실패하면 RUNTIME_ARTIFACT_INVALID 로 끝낸다
  if [ "$FEATURE_LAYOUT" = shared ]; then
    runtime_artifact_verify "$FEATURE_SKILL_DIR/bin" \
      || { echo "[FAIL] RUNTIME_ARTIFACT_INVALID: $RUNTIME_ARTIFACT_DETAIL" >&2; exit 1; }
    runtime_bin feature-watch
  else
    printf '%s\n' "$FEATURE_SKILL_DIR/bin/feature-watch"
  fi
}

manage_watch() { # [--json | --work-dir <dir> --project <path>]
  local bin work_dir="" project="" set_dir="" set_project=""
  if [ "$#" = 0 ]; then
    local app="$HOME/Applications/Feature Watch.app"
    if [ -d "$app" ]; then
      open -a "$app" > /dev/null 2>&1 && return 0
    elif [ -d "/Applications/Feature Watch.app" ]; then
      open -a "/Applications/Feature Watch.app" > /dev/null 2>&1 && return 0
    else
      open -b "$MANAGE_WATCH_BUNDLE_ID" > /dev/null 2>&1 && return 0
    fi
    cat >&2 <<EOF
[FAIL] Feature Watch 앱($MANAGE_WATCH_BUNDLE_ID)이 설치돼 있지 않거나 열리지 않는다. 빌드·설치 순서(자세한 내용: feature-skill 소스 저장소의 docs/feature-watch.md):
  1. Tauri CLI 2 를 설치한다: cargo install tauri-cli --version ^2 --locked
  2. feature-skill 소스 저장소의 apps/feature-watch 에서 앱을 빌드하고 ~/Applications 에 설치한다(docs/feature-watch.md 의 설치 명령)
  3. 다시 feature-skill watch 를 실행한다. 앱 없이 상태만 보려면 feature-skill watch --json
EOF
    exit 1
  fi
  if [ "$#" = 1 ] && [ "$1" = --json ]; then
    bin="$(_manage_watch_bin)" || exit 1
    exec "$bin" snapshot --json
  fi
  while [ "$#" -gt 0 ]; do
    [ "$#" -ge 2 ] || store_fail "watch: $1 뒤에 값이 필요하다 (watch [--json | --work-dir <dir> --project <path>])"
    case "$1" in
      --work-dir) work_dir="$2"; set_dir=1 ;;
      --project) project="$2"; set_project=1 ;;
      *) store_fail "watch: 알 수 없는 인자: $1 (watch [--json | --work-dir <dir> --project <path>])" ;;
    esac
    shift 2
  done
  [ -n "$set_dir" ] && [ -n "$set_project" ] || store_fail "watch: --work-dir 와 --project 를 함께 준다"
  bin="$(_manage_watch_bin)" || exit 1
  exec "$bin" set-work-dir --project "$project" --work-dir "$work_dir"
}
