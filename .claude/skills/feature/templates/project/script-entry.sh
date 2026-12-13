#!/usr/bin/env bash
# feature-skill 호환 진입점 — 예전 스크립트 경로로 부른 명령을 공용 런타임의 같은 이름 스크립트로 넘긴다(파일 이름이 곧 스크립트 이름). 버전은 인자와 현재 디렉터리의 피처가 정한다.
store="${FEATURE_SKILL_HOME:-${XDG_DATA_HOME:-$HOME/.local/share}/feature-skill}"
name="${BASH_SOURCE[0]##*/}"
[ -x "$store/bin/feature-skill" ] \
  || { echo "[FAIL] 이 기기에 공용 런타임이 없다: $store — feature-skill 소스 저장소의 install.sh 를 실행한 뒤 다시 실행한다($name)" >&2; exit 1; }
if [ "$name" = feature-live ]; then   # 종전 뷰어처럼 어디서 부르든 이 파일이 있는 프로젝트를 본다 — 공용 사본은 자기 위치로 프로젝트를 알 수 없다
  cd "$(dirname "$(realpath "$0" 2>/dev/null || echo "$0")")" && set -- --root "$PWD" "$@" || exit 1
fi
exec "$store/bin/feature-skill" exec "$name" "$@"
