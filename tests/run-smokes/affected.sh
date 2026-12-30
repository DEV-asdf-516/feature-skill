#!/usr/bin/env bash
# 변경 경로를 기준으로 실행할 스모크 파일을 판정한다.

# --affected: 기준점 대비 바뀐 경로 → 사례. 확정할 수 없으면 AFFECTED_FULL 에 이유를 남기고 전체로 바꾼다.
AFFECTED_BASE=""; AFFECTED_FULL=""; AFFECTED_CARGO=0; AFFECTED_REASONS=""
affected_note() { AFFECTED_REASONS="${AFFECTED_REASONS}$1"$'\n'; }
affected_full() { [ -n "$AFFECTED_FULL" ] || AFFECTED_FULL="$1"; affected_note "전체로 전환: $1"; }
# 영향 분석의 조회(git·grep)는 실패를 '변경 없음'·'참조 없음'과 가른다 — 실패하면 일부만 읽은 목록으로 고르지 않고 전체로 바꾼다
grep_tests() { # grep 인자... → stdout: 맞는 스모크 파일. grep 이 오류(2 이상)로 끝나면 1
  local rc=0 path files=()
  while IFS= read -r path; do [ -z "$path" ] || files+=("$path"); done <<< "$ALL_TESTS"
  [ "${#files[@]}" -gt 0 ] || return 0
  grep -l "$@" "${files[@]}" 2>/dev/null || rc=$?
  [ "$rc" -le 1 ]
}
refs_to() { grep_tests -F -- "$1"; } # 경로·이름 → stdout: 그 문자열을 담은 스모크 파일(직접 참조)
helper_refs() { # grep 인자... → 그 문자열을 담은 tests/ 도우미를 affected_select 의 helpers 에 더한다(그것을 source 하는 스모크는 전이 단계가 고른다). HELPER_HITS = 이번에 찾은 것. grep 오류면 1
  local h rc
  HELPER_HITS=""
  for h in tests/*.sh; do
    case "$h" in tests/smoke-*.sh|tests/install-smoke.sh|tests/run-smokes.sh|tests/run-smokes/*|tests/case-select.sh|tests/*-regression.sh|tests/regression-pool.sh|tests/regression.config.sh) continue;; esac
    rc=0; grep -l "$@" "$h" > /dev/null 2>&1 || rc=$?
    [ "$rc" -le 1 ] || return 1
    [ "$rc" = 1 ] || HELPER_HITS="$HELPER_HITS $h"
  done
  helpers="$helpers$HELPER_HITS"
}
affected_select() { # → stdout: 선택한 스모크 파일. 전역 AFFECTED_*
  local ref lookup base status path old helpers closure changed diffs untracked f h new st hits hrc=0
  # 명시한 ref 는 사용자가 지정한 대로 해석한다. 기본 기준점은 표시 이름(ref)과 조회 경로(lookup)를 구분한다.
  # origin/main 같은 짧은 이름으로 다시 조회하면 같은 이름의 로컬 브랜치나 태그가 원격 추적 ref 보다 우선할 수 있다.
  if [ -n "$BASE_REF" ]; then ref="$BASE_REF"; lookup="$BASE_REF"
  else
    lookup=refs/remotes/origin/HEAD
    ref="$(git symbolic-ref -q "$lookup" 2>/dev/null)" || hrc=$?
    case "$hrc" in
      0) ref="${ref#refs/remotes/}";;
      1) # 심볼릭이 아닌 직접 참조도 1을 반환한다. 실제로 없을 때만 원격 main으로 대체한다.
        hrc=0
        git rev-parse --verify -q "$lookup" >/dev/null 2>&1 || hrc=$?
        case "$hrc" in
          0) ref=origin/HEAD;;
          1) ref=origin/main; lookup=refs/remotes/origin/main;;
          *) affected_full "기본 기준점 origin/HEAD 를 읽지 못했다(git rev-parse exit $hrc)"; return 0;;
        esac;;
      *) affected_full "기본 기준점 origin/HEAD 를 읽지 못했다(git symbolic-ref exit $hrc)"; return 0;;
    esac
  fi
  if ! base="$(git rev-parse --verify -q "$lookup^{commit}")"; then affected_full "기준점을 찾을 수 없다: $ref"; return 0; fi
  # 명시한 --base 는 그 커밋 자체와 비교한다(그 커밋에만 있는 변경도 차이다). 기본값만 공통 조상으로 바꿔, 원격이 앞서 나간 변경을 섞지 않는다
  if [ -n "$BASE_REF" ]; then affected_note "기준점: $ref → $base (지정한 커밋 그대로)"
  elif ! base="$(git merge-base "$base" HEAD 2>/dev/null)"; then affected_full "기준점 $ref 와 HEAD 의 공통 조상이 없다"; return 0
  else affected_note "기준점: $ref → 공통 조상 $base"; fi
  AFFECTED_BASE="$base"
  diffs="$(git diff --name-status -M "$base" -- . 2>/dev/null)" || { affected_full "변경 목록을 읽지 못했다(git diff exit $?)"; return 0; }
  untracked="$(git ls-files --others --exclude-standard 2>/dev/null)" || { affected_full "untracked 목록을 읽지 못했다(git ls-files exit $?)"; return 0; }
  changed="$diffs"
  while IFS= read -r path; do [ -z "$path" ] || changed+=$'\n'"A"$'\t'"$path"; done <<< "$untracked"
  [ -n "$changed" ] || { affected_full "기준점과 차이가 없다(커밋·staged·unstaged·untracked 모두 없음)"; return 0; }
  # tests/ 공용 도우미를 고치면 그것을 source 하는 다른 도우미까지 따라간다(전이)
  helpers=""
  while IFS=$'\t' read -r status path old; do
    [ -n "$status" ] || continue
    case "$status" in
      D*|R*|C*) affected_full "삭제·이름 변경: $path${old:+ → $old}"; continue;;
    esac
    case "$path" in
      tests/run-smokes.sh|tests/run-smokes/*|tests/case-select.sh|tests/runtime-fixture.sh) affected_full "실행기·공용 런타임 픽스처 변경: $path";;
      tests/smoke-*.sh|tests/install-smoke.sh|tests/validator-fixture-smoke.py) echo "$path"; affected_note "$path: 스모크 자신";;
      tests/*-regression.sh|tests/regression-pool.sh|tests/regression.config.sh) affected_note "$path: 유료 회귀 — 자동 선택하지 않는다"
        hits="$(refs_to "${path##*/}")" || { affected_full "참조 검색 실패(grep 오류): $path"; return 0; }
        [ -z "$hits" ] || { printf '%s\n' "$hits"; affected_note "$path: 참조하는 스모크 $(echo $hits)"; };;
      tests/*) helpers="$helpers $path";;
      rust/crates/feature-codex-app-server/*) AFFECTED_CARGO=1
        hits="$(grep_tests -E 'codex-app-server|app_server|CODEX_BACKEND')" && helper_refs -E 'codex-app-server|app_server|CODEX_BACKEND' || { affected_full "참조 검색 실패(grep 오류): $path"; return 0; }
        printf '%s\n' "$hits"; affected_note "$path: App Server Rust — cargo 검사 + 스모크 $(echo $hits)";;
      rust/*) AFFECTED_CARGO=1; affected_full "Rust 계약 엔진·공용 코드 변경(모든 러너 호출이 쓴다): $path";;
      .claude/skills/feature/*|.claude/skills/feature-patch/*) affected_full "스킬 런타임 변경(대부분의 스모크가 스킬 전체를 복사해 러너를 돈다): $path";;
      .claude/hooks/*|.claude/settings.json)
        hits="$(set -o pipefail; { refs_to "${path##*/}" && refs_to ".claude/hooks"; } | sort -u)" && helper_refs -F -e "${path##*/}" -e ".claude/hooks" || { affected_full "참조 검색 실패(grep 오류): $path"; return 0; }
        if [ -n "$hits" ]; then printf '%s\n' "$hits"; affected_note "$path: 참조하는 스모크 $(echo $hits)"; elif [ -z "$HELPER_HITS" ]; then affected_full "훅 변경을 참조하는 스모크가 없다: $path"; fi
        [ -z "$HELPER_HITS" ] || affected_note "$path: 참조하는 도우미$HELPER_HITS";;
      README.md|CHANGELOG.md|LICENSE|docs/*|install.sh|feature-live|*.sh)
        # docs/ 는 이름 대신 glob(docs/*.md)으로 검사하는 스모크가 있다(smoke-prompt-docs-contract 의 문서 크기·절·명령 검사) — 디렉터리 참조도 본다
        hits="$(set -o pipefail; { refs_to "${path##*/}" && { [ "${path#docs/}" = "$path" ] || refs_to "docs/"; }; } | sort -u)" && helper_refs -F -e "${path##*/}" \
          || { affected_full "참조 검색 실패(grep 오류): $path"; return 0; }
        if [ -n "$hits" ]; then printf '%s\n' "$hits"; affected_note "$path: 참조하는 스모크 $(echo $hits)"
        else case "$path" in *.sh|feature-live) [ -n "$HELPER_HITS" ] || affected_full "실행 파일을 참조하는 스모크가 없다: $path";; *) affected_note "$path: 검사하는 스모크 없음";; esac; fi;;
      *) affected_full "미분류 경로: $path";;
    esac
  done <<< "$changed"
  [ -z "$helpers" ] || {
    closure="$helpers"
    while :; do
      new=""
      for f in $closure; do
        for h in tests/*.sh; do
          case " $closure $new " in *" $h "*) continue;; esac
          case "$h" in tests/smoke-*.sh|tests/install-smoke.sh) continue;; esac
          st=0; grep -qF -- "${f##*/}" "$h" 2>/dev/null || st=$?
          [ "$st" -le 1 ] || { affected_full "참조 검색 실패(grep 오류): $h"; return 0; }
          [ "$st" = 1 ] || new="$new $h"
        done
      done
      [ -n "$new" ] || break
      closure="$closure$new"
    done
    for f in $closure; do
      { hits="$(refs_to "${f#tests/}")" && { [ -n "$hits" ] || hits="$(refs_to "${f##*/}")"; }; } || { affected_full "참조 검색 실패(grep 오류): $f"; return 0; }
      if [ -n "$hits" ]; then printf '%s\n' "$hits"; affected_note "$f: 참조하는 스모크 $(echo $hits)"; else affected_full "참조하는 스모크가 없는 tests/ 파일: $f"; fi
    done
  }
}
