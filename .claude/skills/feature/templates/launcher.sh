#!/usr/bin/env bash
# feature-skill 공용 시작점 — 기본 버전(current)을 한 번 읽어 그 버전의 관리 명령을 물리 경로로 실행한다. feature-skill update 가 관리한다.
self="${BASH_SOURCE[0]}"
while [ -L "$self" ]; do
  link="$(readlink "$self")"
  case "$link" in /*) self="$link" ;; *) self="$(dirname "$self")/$link" ;; esac
done
store="$(cd "$(dirname "$self")/.." && pwd -P)" || exit 1
version="$(readlink "$store/current")" && [ -f "$store/$version/scripts/feature-skill.sh" ] \
  || { echo "[FAIL] 기본 버전이 없거나 불완전하다: $store/current — feature-skill 소스 저장소의 관리 명령으로 update 를 다시 실행한다" >&2; exit 1; }
exec bash "$store/$version/scripts/feature-skill.sh" "$@"
