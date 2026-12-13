#!/usr/bin/env bash
# =============================================================
# feature-skill 첫 설치 — 이 체크아웃을 관리 명령(scripts/feature-skill.sh)에 이어 주기만 한다
# 사용법: ./install.sh [--runtime-dir <dir>] [--replace-entry] [project]
#   1. 소스 저장소 기록이 없으면 이 체크아웃을 적는다(이미 기록된 저장소는 그대로 쓴다)
#   2. 기록된 소스 저장소의 main 커밋을 공용 런타임으로 설치하고 기본 버전으로 쓴다(feature-skill update 와 같다 — 커밋하지 않은 변경은 설치되지 않는다)
#   3. project 를 주면 그 프로젝트를 준비한다(feature-skill init 과 같다)
#   --runtime-dir    빌드 대신 이미 빌드된 런타임(두 실행 파일 + runtime-manifest.json)을 쓴다. 검증은 같다
#   --replace-entry  사용자 스킬 디렉터리에 같은 이름의 다른 항목이 있으면 백업으로 옮기고 공용 진입 문서를 설치한다
# 한 단계가 실패하면 다음 단계를 실행하지 않는다. 이후의 업데이트는 feature-skill update 한 번이다.
# =============================================================
set -euo pipefail
CHECKOUT="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
MANAGE="$CHECKOUT/.claude/skills/feature/scripts/feature-skill.sh"
USAGE="./install.sh [--runtime-dir <dir>] [--replace-entry] [project]"
fail() { echo "[FAIL] $1" >&2; exit 1; }

project=""
update_options=()
while [ "$#" -gt 0 ]; do
  case "$1" in
    --runtime-dir)
      [ "$#" -ge 2 ] && [ -d "$2" ] || fail "--runtime-dir 뒤에 런타임 디렉터리가 필요하다: ${2:-} (사용법: $USAGE)"
      update_options+=(--runtime-dir "$2"); shift ;;
    --replace-entry) update_options+=(--replace-entry) ;;
    --allow-inflight) fail "--allow-inflight 는 없어졌다 — 설치와 업데이트는 실행 중인 피처가 쓰는 버전을 바꾸지 않으므로 넘길 검사가 없다 (사용법: $USAGE)" ;;
    -*) fail "알 수 없는 옵션: $1 (사용법: $USAGE)" ;;
    *) [ -z "$project" ] && [ -n "$1" ] || fail "프로젝트는 하나만 받는다 (사용법: $USAGE)"; project="$1" ;;
  esac
  shift
done
if [ -n "$project" ]; then
  [ -d "$project" ] || fail "프로젝트 디렉터리가 없다: $project"
  git -C "$project" rev-parse --show-toplevel >/dev/null 2>&1 || fail "프로젝트가 git 저장소가 아니다: $project"
fi
command -v jq >/dev/null 2>&1 || fail "jq 가 없다 — 설치한 뒤 다시 실행한다"
[ -f "$MANAGE" ] || fail "소스가 불완전하다: $MANAGE 없음 — 소스 저장소를 온전히 받은 뒤 다시 실행한다"

bash "$MANAGE" source-default "$CHECKOUT"
bash "$MANAGE" update ${update_options[@]+"${update_options[@]}"}
[ -z "$project" ] || bash "$MANAGE" init "$project"
