#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/binding.sh — 피처가 시작한 런타임 버전의 기록(결속): 읽기·생성·대조, 진행 상태가 있는 작업 트리의 판정
# 로더와 관리 명령(scripts/feature-skill.sh)이 source 한다. lib/paths.sh 와 lib/runtime-artifact.sh 가 먼저 있어야 한다. 정의와 상수뿐이다.
# 기록은 작업 트리의 .agent-work/runtime.json 이다 — 진입점이 프로젝트 설정 없이 찾도록 WORK_DIR 과 무관한 고정 위치다. finalize 는 같은 객체를 archive 의
#   manifest.json·finalize.json 에 runtime 으로 남긴다. 형식 1 은 이후 버전도 계속 읽어야 한다.
# 한 번 만든 기록은 어떤 명령도 바꾸지 않는다. 만드는 것은 결속되는 버전 자신의 러너뿐이고, 값은 늘 실행 중인 버전이다. 프로젝트 사본은 만들지도 요구하지도 않는다.
# 실패는 [FAIL] RUNTIME_BINDING_INVALID | RUNTIME_BINDING_MISSING | RUNTIME_BINDING_MISMATCH | RUNTIME_VERSION_INVALID(stderr)와 반환 1 이다. 다른 버전으로 대신하지 않는다.
# =============================================================
BINDING_VERSION=1

binding_runtime_id() { # → stdout: 실행 중인 공용 버전의 id. 프로젝트 사본이면 빈 값
  [ "${FEATURE_LAYOUT:-embedded}" != shared ] || basename "$FEATURE_SKILL_DIR"
}

binding_started() { # working-tree → 0 이면 피처의 진행 상태가 있다(결속이 먼저 있었어야 한다)
  local dir name
  for dir in .agent-work "${WORK_DIR:-.agent-work}"; do
    case "$dir" in /*) ;; *) dir="$1/$dir" ;; esac
    for name in run-state.json contract-state.json feature-contract.json request.txt contract-draft.toon decisions.jsonl native-agent codex-app-server; do
      [ ! -e "$dir/$name" ] || return 0
    done
  done
  return 1
}

_binding_is_archive() { [ ! -e "$1/.git" ]; } # dir → 0 이면 작업 트리가 아니라 finalize archive 다

binding_read() { # working-tree | archive → BINDING_JSON(기록이 없으면 빈 값) BINDING_SOURCE. 읽지 못하거나 모르는 형식이거나 archive 의 사본끼리 다르면 1
  local file copy
  BINDING_JSON=""; BINDING_SOURCE="$1/.agent-work/runtime.json"
  if ! _binding_is_archive "$1"; then
    [ -e "$BINDING_SOURCE" ] || [ -L "$BINDING_SOURCE" ] || return 0
    BINDING_JSON="$(jq -cS . "$BINDING_SOURCE" 2>/dev/null)" || return 1
  else
    for file in finalize.json manifest.json agent-work/runtime.json; do
      [ -f "$1/$file" ] || continue
      BINDING_SOURCE="$1/$file"
      copy="$(jq -cS 'if $whole then . else .runtime // empty end' --argjson whole "$([ "$file" = agent-work/runtime.json ] && echo true || echo false)" "$1/$file" 2>/dev/null)" || return 1
      [ -n "$copy" ] || continue
      [ -z "$BINDING_JSON" ] || [ "$copy" = "$BINDING_JSON" ] || return 1
      BINDING_JSON="$copy"
    done
    [ -n "$BINDING_JSON" ] || return 0
  fi
  jq -e --argjson v "$BINDING_VERSION" '.version == $v and ([.runtime_id, .commit, .manifest_sha256, .origin_root, .created_at] | all(type == "string" and length > 0))
    and (.commit as $c | .runtime_id | startswith($c + "-") and (contains("/") | not))' <<< "$BINDING_JSON" >/dev/null 2>&1
}

binding_invalid_message() { # binding_read 가 1 을 돌려준 뒤
  echo "[FAIL] RUNTIME_BINDING_INVALID: $BINDING_SOURCE — 런타임 결속을 읽을 수 없거나, 형식 $BINDING_VERSION 이 아니거나, archive 의 다른 기록과 다르다. 버전을 추측하지 않는다 — 원래 내용으로 되돌린 뒤 다시 실행한다" >&2
}

binding_missing_message() { # working-tree
  echo "[FAIL] RUNTIME_BINDING_MISSING: $1/.agent-work/runtime.json 이 없는데 피처의 진행 상태가 있다 — 어느 버전으로 시작했는지 추측하지 않는다. 지워진 기록을 되돌린 뒤 다시 실행한다" >&2
}

binding_require() { # working-tree | archive → 0 이 버전으로 계속해도 된다 | 1. 아무것도 쓰지 않는다
  local started=0 bound versions
  # 결속은 진행 상태보다 먼저 생긴다 — 상태를 먼저 보고 기록을 나중에 읽어야 동시에 시작한 실행이 만든 기록을 없다고 보지 않는다
  ! binding_started "$1" || started=1
  binding_read "$1" || { binding_invalid_message; return 1; }
  if [ -z "$BINDING_JSON" ]; then
    [ "${FEATURE_LAYOUT:-embedded}" = shared ] || return 0
    if _binding_is_archive "$1"; then
      echo "[INFO] 이 archive 에는 런타임 결속이 없다(프로젝트 사본이 만든 기록) — 지금 버전 $(binding_runtime_id) 으로 읽는다: $1" >&2
    elif [ "$started" = 1 ]; then
      binding_missing_message "$1"; return 1
    fi
    return 0
  fi
  bound="$(jq -r .runtime_id <<< "$BINDING_JSON")"
  if [ "$bound" != "$(binding_runtime_id)" ]; then
    if [ "${FEATURE_LAYOUT:-embedded}" = shared ]; then versions="$(dirname "$FEATURE_SKILL_DIR")"; else versions="$(release_home)/versions"; fi
    echo "[FAIL] RUNTIME_BINDING_MISMATCH: 이 피처는 런타임 $bound 에 결속돼 있다($BINDING_SOURCE) — 지금 실행한 것은 ${FEATURE_SKILL_DIR}. 결속은 바뀌지 않는다. 같은 인자로 결속 버전을 실행한다: bash $versions/$bound/scripts/$(basename "$0")" >&2
    return 1
  fi
  [ "$(jq -r .manifest_sha256 <<< "$BINDING_JSON")" = "$(_runtime_artifact_sha256 "$FEATURE_SKILL_DIR/release-manifest.json")" ] \
    || { echo "[FAIL] RUNTIME_VERSION_INVALID: manifest: $FEATURE_SKILL_DIR/release-manifest.json 의 해시가 결속($BINDING_SOURCE)과 다르다 — 같은 id 의 다른 내용으로 이어 가지 않는다" >&2; return 1; }
}

binding_create() { # working-tree → 0 이 버전에 결속돼 있다(방금 만들었거나 이미 같다) | 1. 완성한 임시 파일을 하드 링크로 게시한다 — 이미 있으면 실패하므로 동시에 시작해도 하나만 남는다
  local file="$1/.agent-work/runtime.json" tmp
  if [ "${FEATURE_LAYOUT:-embedded}" = shared ] && [ ! -e "$file" ] && [ ! -L "$file" ] && ! binding_started "$1"; then
    tmp="$file.tmp.$$"
    mkdir -p "$1/.agent-work" \
      && jq -n --argjson v "$BINDING_VERSION" --arg id "$(binding_runtime_id)" --arg commit "$(jq -r .commit "$FEATURE_SKILL_DIR/release-manifest.json")" \
        --arg sha "$(_runtime_artifact_sha256 "$FEATURE_SKILL_DIR/release-manifest.json")" --arg origin "$FEATURE_ORIGIN_ROOT" --arg now "$(date '+%FT%T%z')" \
        '{version: $v, runtime_id: $id, commit: $commit, manifest_sha256: $sha, origin_root: $origin, created_at: $now}' > "$tmp" \
      || { echo "[FAIL] 런타임 결속을 쓰지 못했다: $tmp" >&2; return 1; }
    ln "$tmp" "$file" 2>/dev/null || true
    rm -f "$tmp"
    [ -f "$file" ] || { echo "[FAIL] 런타임 결속을 게시하지 못했다(하드 링크 실패): $file" >&2; return 1; }
  fi
  binding_require "$1"
}

binding_object() { # working-tree → stdout: archive 에 실을 결속 객체(없으면 null)
  binding_read "$1" || { binding_invalid_message; return 1; }
  printf '%s\n' "${BINDING_JSON:-null}"
}
