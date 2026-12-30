#!/usr/bin/env bash
# =============================================================
# 스모크: 스모크 병렬 실행기(tests/run-smokes.sh)의 계획·선택(--plan·--affected·--strict-selectors)과 작업 집합·판정·집계의 계산 실패 — 모델 호출 없음
# 파일 경로: tests/smoke-run-smokes-plan.sh
# 사용법: bash tests/smoke-run-smokes-plan.sh   (어디서든 실행 가능)
#
# 공용 준비(사례 디렉터리·가짜 스모크·실행 도우미): tests/run-smokes-fixture.sh
#  22. --plan·잘못된 옵션 조합(125, -j 0·00 포함)·--affected 의 기준점·커밋/unstaged/untracked·실행기 변경·이름 변경·미분류·기준점 오류·
#      갈라진 기준점(명시한 --base 는 그 커밋 그대로, 기본값만 공통 조상)
#  35. --affected 조회 실패(git diff·git ls-files·참조 grep -l 일부 파일 오류·도우미 전이 grep -qF 오류) → 일부 목록으로 고르지 않고 전체
#  36. 순서 정렬(sort -k1,1nr)이 첫 줄만 내고 실패·실패 없이 줄을 빠뜨림 → 계획 순서로 둘 다 실행(A 통과·B 실패 → exit 1), MISSING 0
#  37. 목록 대조는 두 목록을 모두 읽은 뒤에만 — a: 사례 기록(A·A)을 읽는 sort 가 일부만 내고 실패, b: 기대 목록 sort 가 기록과 같은 값을 내고 실패 → INCONCLUSIVE·125,
#      c: 구간 이름 정렬이 끼어든 기록을 빼고 실패 → 뒤 묶음 미실행·INCONCLUSIVE·125
#  38. 계획·집계 계산 실패 — a: 묶음 선언을 읽는 awk 실패 → 실행 전 125, b: 결과 줄 중복은 sort 가 중복을 지우고 실패해도 DUPLICATE·125
#  39. 시간 초과 표식을 쓸 수 없음(로그 디렉터리 0555) — 감시자의 마감 도달·끝 시각 초과(시계 점프), 나누지 않은 파일·묶음(뒤 묶음은 한도 소진) → TIMEOUT·124, 작업마다 한 번
#  40. 감시자 pid 게시 실패 + 게시 실패 표식도 못 씀 → TERM 에 exit 0 한 스모크도 통과가 아니라 MISSING·125
#  41. --affected 기본 기준점: 심볼릭 origin/HEAD·심볼릭 아닌 origin/HEAD → 그 기준, 없음 → origin/main, 읽지 못함(0000)·손상·끊긴 심볼릭 → 전체
#      기본값은 같은 이름의 로컬 브랜치·태그를 피하고, 원격 HEAD 존재 여부 조회 오류는 전체로 전환한다.
#  42. 실제 smoke-native-continuation 의 C10·C11 → 같은 묶음(C8+C9+C10+C11)으로 선택
#  43. --strict-selectors — 이름이 서로 포함되는 두 파일에서 정확한 이름만 받고, 잘못된 선택자는 모두 모아 exit 125(빌드·스모크 0회),
#      --plan --json 과 실제 실행의 작업·진단이 같고, 엄격하지 않은 실행의 결과는 그대로다
# =============================================================
set -u
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/run-smokes-fixture.sh"

# ---- 22. 프로파일·계획 — --plan 은 실행하지 않는다, 패턴+프로파일·잘못된 -j 는 125, --affected 는 바뀐 파일만(확정 불가면 이유와 함께 전체)
new_case profiles
smoke smoke-one.sh 'touch "$PIDS/one"'; smoke smoke-two.sh 'touch "$PIDS/two"'
cp "$(dirname "$SRC")/case-select.sh" "$CASE/tests/case-select.sh"
(cd "$CASE" && bash tests/run-smokes.sh --plan smoke-one > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 0 ] && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q 'smoke-two' <<< "$OUT" && [ ! -e "$CASE/pids/one" ] && ok "22: --plan 은 계획만" || fail "22: --plan — exit $RC — $OUT"
for args in "--quick smoke-one" "-j 0" "-j 00" "--base main" "--quick --full"; do
  (cd "$CASE" && bash tests/run-smokes.sh $args > out.txt 2>&1); RC=$?
  [ "$RC" = 125 ] && [ ! -e "$CASE/pids/one" ] && ok "22: '$args' → 125" || fail "22: '$args' — exit $RC — $(cat "$CASE/out.txt")"
done
printf 'pids/\nout.txt\nerr.txt\n.agent-work/\n' > "$CASE/.gitignore"
git -C "$CASE" init -q -b main && git -C "$CASE" add -A && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qm base && git -C "$CASE" branch base || fail "22: 저장소 준비 실패"
affected_plan() { (cd "$CASE" && bash tests/run-smokes.sh --affected --base base --plan > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"; }
affected_plan
[ "$RC" = 0 ] && grep -q '전체로 전환: 기준점과 차이가 없다' <<< "$OUT" && grep -q '작업 tests/smoke-two.sh' <<< "$OUT" && ok "22: 차이 없음 → 이유와 함께 전체" || fail "22: 차이 없음 — $OUT"
echo '# changed' >> "$CASE/tests/smoke-one.sh"; affected_plan
[ "$RC" = 0 ] && grep -q "실행 프로파일 affected" <<< "$OUT" && grep -q "영향: 기준점: base → $(git -C "$CASE" rev-parse base) (지정한 커밋 그대로)" <<< "$OUT" \
  && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-two.sh' <<< "$OUT" && ok "22: unstaged 스모크 변경 → 그 스모크만, 기준 SHA 출력" || fail "22: unstaged — $OUT"
git -C "$CASE" -c user.email=s@t -c user.name=s commit -qam one; printf '#!/usr/bin/env bash\n' > "$CASE/tests/smoke-three.sh"; affected_plan
grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && grep -q '작업 tests/smoke-three.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-two.sh' <<< "$OUT" \
  && ok "22: 기본 브랜치에 커밋한 변경 + untracked 새 스모크"|| fail "22: 커밋·untracked — $OUT"
echo '# runner' >> "$CASE/tests/run-smokes.sh"; affected_plan
grep -q '전체로 전환: 실행기·공용 런타임 픽스처 변경: tests/run-smokes.sh' <<< "$OUT" && grep -q '작업 tests/smoke-two.sh' <<< "$OUT" && ok "22: 실행기 변경 → 전체" || fail "22: 실행기 — $OUT"
git -C "$CASE" checkout -q -- tests/run-smokes.sh
echo '# changed' >> "$CASE/tests/run-smokes/order.sh"; affected_plan
[ "$RC" = 0 ] && grep -qF '전체로 전환: 실행기·공용 런타임 픽스처 변경: tests/run-smokes/order.sh' <<< "$OUT" &&
  grep -q '작업 tests/smoke-two.sh' <<< "$OUT" && ok "22: 실행기 모듈 변경 → 전체" || fail "22: 실행기 모듈 — $OUT"
git -C "$CASE" checkout -q -- tests/run-smokes/order.sh
git -C "$CASE" mv tests/smoke-two.sh tests/smoke-2.sh; affected_plan
grep -q '전체로 전환: 삭제·이름 변경' <<< "$OUT" && ok "22: 이름 변경 → 전체" || fail "22: 이름 변경 — $OUT"
git -C "$CASE" mv tests/smoke-2.sh tests/smoke-two.sh
printf '#!/usr/bin/env bash\nfor f in "$ROOT"/docs/*.md; do :; done\n' > "$CASE/tests/smoke-docs.sh"
git -C "$CASE" add tests/smoke-docs.sh && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qm docs-smoke && git -C "$CASE" branch -f base HEAD
mkdir -p "$CASE/docs"; echo '# 새 문서' > "$CASE/docs/guide.md"; affected_plan
grep -q '작업 tests/smoke-docs.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q '전체로 전환' <<< "$OUT" \
  && ok "22: docs/ 문서 변경 → 문서를 glob 으로 검사하는 스모크(이름 참조가 없어도)" || fail "22: 문서 변경 — $OUT"
# 참조가 스모크가 아니라 그 스모크가 source 하는 도우미에만 있어도 고른다
printf '# .claude/hooks\n' > "$CASE/tests/hook-fixture.sh"; printf '#!/usr/bin/env bash\nsource tests/hook-fixture.sh\n' > "$CASE/tests/smoke-hooked.sh"
git -C "$CASE" add -A && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qm hooked && git -C "$CASE" branch -f base HEAD
mkdir -p "$CASE/.claude/hooks"; echo ':' > "$CASE/.claude/hooks/guard.sh"; affected_plan
grep -q '작업 tests/smoke-hooked.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q '전체로 전환' <<< "$OUT" \
  && ok "22: 훅 변경 → 참조가 도우미에만 있는 스모크도" || fail "22: 도우미를 거친 참조 — $OUT"
echo x > "$CASE/unknown.cfg"; affected_plan
grep -q '전체로 전환: 미분류 경로: unknown.cfg' <<< "$OUT" && ok "22: 미분류 경로 → 전체" || fail "22: 미분류 — $OUT"
(cd "$CASE" && bash tests/run-smokes.sh --affected --base no-such-ref --plan > out.txt 2>&1); OUT="$(cat "$CASE/out.txt")"
grep -q '전체로 전환: 기준점을 찾을 수 없다: no-such-ref' <<< "$OUT" && ok "22: 기준점 오류 → 전체" || fail "22: 기준점 오류 — $OUT"
# 갈라진 기준점 — side 는 smoke-two 를, main 은 smoke-one 을 바꾼다. 명시한 --base side 는 그 커밋 자체와 비교해 둘 다 고르고,
# 기본값(origin/HEAD 가 없으면 origin/main = side)은 공통 조상과 비교해 이 브랜치의 smoke-one 만 고른다
git -C "$CASE" add -A && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qm wip && fork="$(git -C "$CASE" rev-parse HEAD)" \
  && git -C "$CASE" checkout -q -b side && echo '# side' >> "$CASE/tests/smoke-two.sh" && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qam side \
  && git -C "$CASE" checkout -q main && echo '# main' >> "$CASE/tests/smoke-one.sh" && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qam main-one \
  && git -C "$CASE" update-ref refs/remotes/origin/main side || fail "22: 갈라진 기준점 준비 실패"
(cd "$CASE" && bash tests/run-smokes.sh --affected --base side --plan > out.txt 2>&1); OUT="$(cat "$CASE/out.txt")"
grep -q "영향: 기준점: side → $(git -C "$CASE" rev-parse side) (지정한 커밋 그대로)" <<< "$OUT" && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && grep -q '작업 tests/smoke-two.sh' <<< "$OUT" \
  && ! grep -q '전체로 전환' <<< "$OUT" && ok "22: 명시한 --base(갈라진 브랜치) → 그 커밋과 비교, 양쪽 변경 모두" || fail "22: 명시한 기준점 — $OUT"
(cd "$CASE" && bash tests/run-smokes.sh --affected --plan > out.txt 2>&1); OUT="$(cat "$CASE/out.txt")"
grep -q "영향: 기준점: origin/main → 공통 조상 $fork" <<< "$OUT" && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-two.sh' <<< "$OUT" \
  && ok "22: 기본 기준점(origin/main) → 공통 조상과 비교, 이 브랜치 변경만" || fail "22: 기본 기준점 — $OUT"

# ---- 35. --affected 의 조회 실패는 일부만 읽은 목록으로 고르지 않고 전체로 — git diff·git ls-files 실패, 참조 검색(grep -l)이 마지막 파일을 못 읽고 2,
#      도우미 전이 검색(grep -qF)이 2. smoke-one 은 README.md·helper-b.sh 를, smoke-two 는 README.md·helper-a.sh 를 참조하고 helper-b 는 helper-a 를 source 한다
aff_repo() { # case-name
  new_case "$1"; mkdir -p "$CASE/fakebin"
  smoke smoke-one.sh '# README.md helper-b.sh'; smoke smoke-two.sh '# README.md helper-a.sh'
  cp "$(dirname "$SRC")/case-select.sh" "$CASE/tests/case-select.sh"
  printf '# helper\n' > "$CASE/tests/helper-a.sh"; printf 'source helper-a.sh\n' > "$CASE/tests/helper-b.sh"
  printf 'pids/\nout.txt\nfakebin/\n.agent-work/\n' > "$CASE/.gitignore"; echo readme > "$CASE/README.md"
  git -C "$CASE" init -q -b main && git -C "$CASE" add -A && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qm base && git -C "$CASE" branch base \
    || fail "35: 저장소 준비 실패"
}
aff_plan() { (cd "$CASE" && PATH="$CASE/fakebin:$PATH" bash tests/run-smokes.sh --affected --base base --plan > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"; }
for sub in diff ls-files; do
  aff_repo "aff-git-$sub"; echo '# x' >> "$CASE/tests/smoke-one.sh"; smoke smoke-three.sh ':'
  printf '#!/bin/sh\n[ "$1" = %q ] && { echo "fatal: injected" >&2; exit 128; }\nexec %q "$@"\n' "$sub" "$(command -v git)" > "$CASE/fakebin/git"; chmod +x "$CASE/fakebin/git"
  aff_plan
  [ "$RC" = 0 ] && grep -q "전체로 전환: .*(git $sub exit 128)" <<< "$OUT" && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && grep -q '작업 tests/smoke-three.sh' <<< "$OUT" \
    && ok "35: git $sub 실패 → 전체" || fail "35: git $sub 실패 — exit $RC — $OUT"
done
aff_repo aff-grep-l; echo more >> "$CASE/README.md"
printf '#!/usr/bin/env bash\ncase "$1" in -l*) args=("$@"); %q "${args[@]:0:$(($# - 1))}"; exit 2;; esac\nexec %q "$@"\n' "$(command -v grep)" "$(command -v grep)" > "$CASE/fakebin/grep"; chmod +x "$CASE/fakebin/grep"
aff_plan
[ "$RC" = 0 ] && grep -q '전체로 전환: 참조 검색 실패(grep 오류): README.md' <<< "$OUT" && grep -q '실행 프로파일 full' <<< "$OUT" \
  && ok "35: 참조 검색이 일부 파일을 못 읽음(grep -l exit 2) → 일부 목록이 아니라 전체" || fail "35: grep -l 오류 — exit $RC — $OUT"
aff_repo aff-grep-q; echo '# y' >> "$CASE/tests/helper-a.sh"
printf '#!/usr/bin/env bash\n[ "$1" = -qF ] && exit 2\nexec %q "$@"\n' "$(command -v grep)" > "$CASE/fakebin/grep"; chmod +x "$CASE/fakebin/grep"
aff_plan
[ "$RC" = 0 ] && grep -q '전체로 전환: 참조 검색 실패(grep 오류): tests/' <<< "$OUT" && grep -q '실행 프로파일 full' <<< "$OUT" \
  && ok "35: 도우미 전이 검색 오류(grep -qF exit 2) → helper-b 를 놓친 채 고르지 않고 전체" || fail "35: grep -qF 오류 — exit $RC — $OUT"

REAL_SORT="$(command -v sort)"
fake_tool() { # name script-body — fakebin 에 둔다(PATH 앞에 붙여 실행)
  mkdir -p "$CASE/fakebin"; printf '#!/usr/bin/env bash\n%s\n' "$2" > "$CASE/fakebin/$1"; chmod +x "$CASE/fakebin/$1"
}
run_fake() { # env-assignments... — fakebin 을 PATH 앞에 두고 -j 1 로 실행. 결과: RC, OUT
  (cd "$CASE" && env PATH="$CASE/fakebin:$PATH" SMOKE_PROGRESS_SEC=0 "$@" bash tests/run-smokes.sh -j 1 > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
}
# 36b. 같은 파일의 묶음이 흩어져 파일 한도를 직렬로 쓰지 않게 한다. 작업·한도는 유지한다.
new_case shared_budget_order
shard_smoke smoke-group.sh 'A | B' "$PASS_BODY"
smoke smoke-other.sh "$PASS_BODY"
mkdir -p "$CASE/.agent-work"
printf '%s\t%s\tPASS\n' tests/smoke-group.sh@A 20 tests/smoke-group.sh@B 90 tests/smoke-other.sh 60 > "$CASE/.agent-work/smoke-timings.tsv"
ordered_jobs() {
  SMOKE_TIMEOUT_SEC="$1" bash "$CASE/tests/run-smokes.sh" --plan -j "$2" | sed -n 's/^  작업 tests\/smoke-//p' | paste -sd, -
}
[ "$(ordered_jobs 100 2)" = "group.sh@B,group.sh@A,other.sh" ] &&
  [ "$(ordered_jobs 120 2)" = "group.sh@B,other.sh,group.sh@A" ] &&
  [ "$(ordered_jobs 100 1)" = "group.sh@B,other.sh,group.sh@A" ] &&
  ok "36b: 파일 한도에 닿을 때만 같은 파일의 묶음을 모음" || fail "36b: 예상 시간과 파일 한도에 따른 순서 오류"

# ---- 36. 작업 집합은 실행 순서를 정하기 전에 확정한다 — 순서 정렬(sort -k1,1nr)이 첫 줄만 내고 실패하거나(exit 2) 실패 없이 줄을 빠뜨려도(exit 0)
#      알리고 계획 순서로 둘 다 돈다(A 통과·B 실패 → exit 1). 누락 대조도 작업 집합 기준이라 줄어든 순서 목록이 B 를 감추지 못한다
for mode in fail drop; do
  new_case "order-$mode"
  fake_tool sort "case \"\$*\" in *-k1,1nr*) $(printf %q "$REAL_SORT") \"\$@\" | head -n 1; [ $mode = drop ] || exit 2; exit 0;; esac
exec $(printf %q "$REAL_SORT") \"\$@\""
  smoke smoke-oa.sh 'touch "$PIDS/ran-a"'; smoke smoke-ob.sh 'touch "$PIDS/ran-b"; exit 1'
  run_fake
  [ "$RC" = 1 ] && [ -e "$CASE/pids/ran-a" ] && [ -e "$CASE/pids/ran-b" ] && grep -q '실행 순서를 정하지 못했다' <<< "$OUT" && grep -q '^FAIL tests/smoke-ob.sh ' <<< "$OUT" \
    && grep -q 'MISSING 0$' <<< "$OUT" && ok "36: 순서 정렬 $mode → 계획 순서로 둘 다 실행, B 실패·exit 1" || fail "36: 순서 정렬 $mode — exit $RC — $OUT"
done

# ---- 37. 판정의 목록 대조는 두 목록을 모두 읽은 뒤에만 비교한다
#      a: 사례 기록 A·A(중복)를 읽는 sort 가 첫 줄만 내고 실패 → 기대 A 와 같아 보여도 INCONCLUSIVE·exit 125
new_case cases-got
fake_tool sort "case \"\${1:-}\" in */cases/smoke-cg.sh@A) head -n 1 \"\$1\"; exit 2;; esac
exec $(printf %q "$REAL_SORT") \"\$@\""
shard_smoke smoke-cg.sh 'A | B' 'if smoke_case A; then smoke_case_done A; smoke_case_done A; fi
if smoke_case B; then smoke_case_done B; fi'
run_fake
[ "$RC" = 125 ] && grep -q '^  · FAIL tests/smoke-cg.sh@A [0-9]*s INCONCLUSIVE(cases: 기록을 읽지 못했다)$' <<< "$OUT" && grep -q '^FAIL tests/smoke-cg.sh [0-9]*s INCONCLUSIVE(' <<< "$OUT" \
  && ok "37a: 사례 기록을 읽는 sort 가 일부만 내고 실패 → 중복 A 를 통과로 세지 않음·exit 125" || fail "37a: 기록 읽기 실패 — exit $RC — $OUT"
#      b: 기대 목록을 만드는 sort 가 기록(B·B)과 같은 값을 내고 실패 → INCONCLUSIVE·exit 125(다른 묶음 A 는 통과)
new_case cases-want
fake_tool sort "if [ \"\$#\" = 0 ]; then in=\"\$(cat)\"; [ -n \"\$in\" ] || exit 0
  if [ \"\$in\" = B ]; then printf 'B\nB\n'; exit 2; fi
  printf '%s\n' \"\$in\" | $(printf %q "$REAL_SORT"); exit \$?; fi
exec $(printf %q "$REAL_SORT") \"\$@\""
shard_smoke smoke-cw.sh 'A | B' 'if smoke_case A; then smoke_case_done A; fi
if smoke_case B; then smoke_case_done B; smoke_case_done B; fi'
run_fake
[ "$RC" = 125 ] && grep -q '^  · FAIL tests/smoke-cw.sh@B [0-9]*s INCONCLUSIVE(cases: 기록을 읽지 못했다)$' <<< "$OUT" && grep -q '^  · PASS tests/smoke-cw.sh@A ' <<< "$OUT" \
  && ok "37b: 기대 목록 생성이 실패 → 같은 값이어도 비교하지 않고 INCONCLUSIVE·exit 125" || fail "37b: 기대 목록 실패 — exit $RC — $OUT"
#      c: 구간 이름 대조 — A 가 이름 목록에 없는 기록(zzz)을 끼워 넣고, 이름을 정렬하는 sort 가 그 기록을 빼고 실패 → B 는 시작하지 않고 INCONCLUSIVE·exit 125
new_case names-sort
fake_tool sort "if [ \"\$#\" = 0 ] && [ -e $(printf %q "$CASE/pids/arm") ]; then in=\"\$(cat)\"
  case \"\$in\" in *zzz*) printf '%s\n' \"\$in\" | grep -vx zzz | $(printf %q "$REAL_SORT"); exit 2;; esac
  printf '%s\n' \"\$in\" | $(printf %q "$REAL_SORT"); exit \$?; fi
exec $(printf %q "$REAL_SORT") \"\$@\""
shard_smoke smoke-cn.sh 'A | B' 'logs="${FEATURE_SKILL_HOME%/no-store/feature-skill}"
if smoke_case A; then echo - > "$logs/shards/smoke-cn.sh.iv/zzz"; touch "$PIDS/arm"; smoke_case_done A; fi
if smoke_case B; then touch "$PIDS/ran-b"; smoke_case_done B; fi'
run_fake
[ "$RC" = 125 ] && [ ! -e "$CASE/pids/ran-b" ] && grep -q '^  · FAIL tests/smoke-cn.sh@B [0-9]*s INCONCLUSIVE(묶음 구간 읽기 실패(이름 목록))$' <<< "$OUT" \
  && ok "37c: 이름 목록 정렬 실패 → 끼어든 기록을 놓친 채 뒤 묶음을 시작하지 않음·exit 125" || fail "37c: 이름 대조 — exit $RC — $OUT"

# ---- 38. 계획·집계의 계산 실패는 확정하지 않는다
#      a: 묶음 선언을 읽는 awk 가 실패 → 실행 전 125, 아무것도 시작하지 않음
new_case decl-read
fake_tool awk "case \"\$*\" in *smoke-shards*) exit 2;; esac
exec $(printf %q "$(command -v awk)") \"\$@\""
shard_smoke smoke-dr.sh 'A | B' 'touch "$PIDS/ran"; for c in A B; do smoke_case $c && smoke_case_done $c; done'
run_fake
[ "$RC" = 125 ] && [ ! -e "$CASE/pids/ran" ] && grep -q '선언을 읽지 못했다' <<< "$OUT" && ok "38a: 묶음 선언 읽기 실패 → 실행 전 125" || fail "38a: 선언 읽기 — exit $RC — $OUT"
#      b: 결과 줄 중복 — 스모크가 자기 작업 줄을 하나 더 쓰고, 정렬(sort)이 중복을 지우고 실패해도 DUPLICATE·exit 125
new_case dup-agg
fake_tool sort "if [ \"\$#\" = 0 ]; then $(printf %q "$REAL_SORT") -u; exit 2; fi
exec $(printf %q "$REAL_SORT") \"\$@\""
smoke smoke-dd.sh 'logs="${FEATURE_SKILL_HOME%/no-store/feature-skill}"; printf "PASS tests/smoke-dd.sh 0s\n" >> "$logs/jobs.txt"'
run_fake
[ "$RC" = 125 ] && grep -q '^DUPLICATE tests/smoke-dd.sh$' <<< "$OUT" && ok "38b: 결과 줄 중복은 정렬 실패와 무관하게 DUPLICATE·exit 125" || fail "38b: 중복 집계 — exit $RC — $OUT"

# ---- 39. 시간 초과 판정은 표식 파일에 기대지 않는다 — 스모크가 로그 디렉터리를 0555 로 바꿔 <작업>.timeout 을 만들 수 없게 해도 TIMEOUT·exit 124,
#      작업마다 한 번씩 센다. a: 감시자가 마감에 도달(TERM 에 exit 0 하는 스모크), b: 스스로 끝났지만 끝 시각이 마감을 넘음(32b 의 시계 점프).
#      묶음(A | B, -j 1)은 A 가 한도를 다 써 B 는 시작하지 않는다(한도 소진도 표식 없이 TIMEOUT)
LOCK_LOGS='logs="${FEATURE_SKILL_HOME%/no-store/feature-skill}"; [ -f "$logs/jobs.txt" ] && chmod 0555 "$logs" || exit 9'
marker_case() { # label expect-lines expect-count
  local lg; lg="$(logs_of)"; [ -z "$lg" ] || chmod u+w "$lg"
  if [ "$(id -u)" = 0 ]; then ok "39$1: root 라 표식 쓰기 실패를 만들 수 없어 건너뜀"; return 0; fi
  [ "$RC" = 124 ] && [ "$(grep -c "$2" <<< "$OUT")" = "$3" ] && grep -q "TIMEOUT $3 /" <<< "$OUT" && [ -z "$(find "$lg" -maxdepth 1 -name '*.timeout' 2>/dev/null)" ] \
    && ok "39$1: 표식을 못 써도 TIMEOUT·exit 124(작업 $3개, 한 번씩)" || fail "39$1: 표식 쓰기 실패 — exit $RC — $OUT"
}
new_case marker-dog-file
smoke smoke-md.sh "trap 'exit 0' TERM; $LOCK_LOGS; $REAL_SLEEP 4 & wait \$!"
run_fake SMOKE_TIMEOUT_SEC=1
marker_case a-file '^FAIL tests/smoke-md.sh [0-9]*s TIMEOUT(1s)$' 1
new_case marker-dog-shard
shard_smoke smoke-ms.sh 'A | B' "trap 'exit 0' TERM
if smoke_case A; then $LOCK_LOGS; $REAL_SLEEP 4 & wait \$!; fi
if smoke_case B; then touch \"\$PIDS/ran-b\"; fi"
run_fake SMOKE_TIMEOUT_SEC=1
[ ! -e "$CASE/pids/ran-b" ] || fail "39a-shard: 한도를 다 쓴 뒤 B 가 시작됨"
marker_case a-shard '^  · FAIL tests/smoke-ms.sh@[AB] [0-9]*s TIMEOUT(1s)$' 2
new_case marker-jump-file; jump_perl
smoke smoke-mj.sh "sleep 1; $LOCK_LOGS; touch \"\$PIDS/jump\""
run_fake SMOKE_TIMEOUT_SEC=5
marker_case b-file '^FAIL tests/smoke-mj.sh [0-9]*s TIMEOUT(5s)$' 1
new_case marker-jump-shard; jump_perl
shard_smoke smoke-mk.sh 'A | B' "if smoke_case A; then sleep 1; $LOCK_LOGS; touch \"\$PIDS/jump\"; smoke_case_done A; fi
if smoke_case B; then touch \"\$PIDS/ran-b\"; smoke_case_done B; fi"
run_fake SMOKE_TIMEOUT_SEC=5
[ ! -e "$CASE/pids/ran-b" ] || fail "39b-shard: 한도를 다 쓴 뒤 B 가 시작됨"
marker_case b-shard '^  · FAIL tests/smoke-mk.sh@[AB] [0-9]*s TIMEOUT(5s)$' 2

# ---- 40. 감시자가 자기 pid 를 게시하지 못하고 게시 실패 표식도 쓰지 못하면(mv 실패 + 로그 디렉터리 0555) 감시자의 종료 코드로 알아
#      결과를 확정하지 않는다 — 감시자가 끝낸 스모크가 TERM 에 exit 0 해도 통과가 아니라 MISSING·exit 125
#      감시자의 게시는 스모크가 TERM 처리기를 건 뒤에 실패시킨다(그 전에 TERM 을 받으면 exit 143 이라 게시 실패와 무관하게 INCONCLUSIVE 다)
new_case dog-unowned
fake_tool mv "case \"\${3:-}\" in *.dog) n=0; while [ ! -e $(printf %q "$CASE/pids/ready") ] && [ \$n -lt 100 ]; do $REAL_SLEEP 0.05; n=\$((n + 1)); done
  chmod 0555 \"\${3%/pgids/*}\"; exit 1;; esac
exec /bin/mv \"\$@\""
smoke smoke-du.sh "trap 'exit 0' TERM; touch \"\$PIDS/ready\"; $REAL_SLEEP 5 & wait \$!"
run_fake
lg="$(logs_of)"; [ -z "$lg" ] || chmod u+w "$lg"
if [ "$(id -u)" = 0 ]; then ok "40: root 라 표식 쓰기 실패를 만들 수 없어 건너뜀"
else
  [ "$RC" = 125 ] && grep -q '^MISSING tests/smoke-du.sh$' <<< "$OUT" && ! grep -q '^PASS tests/smoke-du.sh' <<< "$OUT" \
    && ok "40: 감시자 게시 실패(표식 없음) → MISSING·exit 125" || fail "40: 감시자 게시 실패 — exit $RC — $OUT"
fi

# ---- 41. --affected 의 기본 기준점 — origin/HEAD 가 trunk 를 가리키고 main 은 smoke-two 를 바꾼 다음 커밋, 작업 트리는 smoke-one 을 바꿨다.
#      심볼릭(trunk)·심볼릭 아닌 ref(trunk 커밋)는 그 기준으로 둘 다, 없으면 origin/main 으로 smoke-one 만, 읽지 못함(0000)·손상·끊긴 심볼릭은 전체
aff_repo aff-head
git -C "$CASE" update-ref refs/remotes/origin/trunk HEAD && git -C "$CASE" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/trunk \
  && echo '# two' >> "$CASE/tests/smoke-two.sh" && git -C "$CASE" -c user.email=s@t -c user.name=s commit -qam two && git -C "$CASE" update-ref refs/remotes/origin/main HEAD \
  && echo '# one' >> "$CASE/tests/smoke-one.sh" || fail "41: 저장소 준비 실패"
head_plan() { (cd "$CASE" && bash tests/run-smokes.sh --affected --plan > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"; }
both() { grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && grep -q '작업 tests/smoke-two.sh' <<< "$OUT"; }
head_plan
[ "$RC" = 0 ] && both && grep -q '기준점: origin/trunk → 공통 조상' <<< "$OUT" && ok "41: 심볼릭 origin/HEAD → trunk 기준, 둘 다" || fail "41: 심볼릭 — $OUT"
ref="$CASE/.git/refs/remotes/origin/HEAD"
if [ ! -f "$ref" ]; then ok "41: files 참조 저장소가 아니라 권한·손상 사례를 건너뜀"
else
  if [ "$(id -u)" != 0 ]; then
    chmod 000 "$ref"; head_plan; chmod 644 "$ref"
    [ "$RC" = 0 ] && both && grep -q '전체로 전환: 기본 기준점 origin/HEAD 를 읽지 못했다(git symbolic-ref exit ' <<< "$OUT" && grep -q '실행 프로파일 full' <<< "$OUT" \
      && ok "41: origin/HEAD 를 읽지 못함 → origin/main 으로 바꾸지 않고 전체" || fail "41: 권한 오류 — $OUT"
  fi
  cp "$ref" "$CASE/pids/head.bak"; echo garbage > "$ref"; head_plan; cp "$CASE/pids/head.bak" "$ref"
  [ "$RC" = 0 ] && grep -q '전체로 전환: 기본 기준점 origin/HEAD 를 읽지 못했다' <<< "$OUT" && ok "41: 손상된 origin/HEAD → 전체" || fail "41: 손상 — $OUT"
fi
git -C "$CASE" update-ref --no-deref refs/remotes/origin/HEAD "$(git -C "$CASE" rev-parse origin/trunk)"; head_plan
[ "$RC" = 0 ] && both && grep -q '기준점: origin/HEAD → 공통 조상' <<< "$OUT" && ok "41: 심볼릭이 아닌 origin/HEAD → 그 커밋 기준, 둘 다" || fail "41: 심볼릭 아님 — $OUT"
git -C "$CASE" update-ref -d --no-deref refs/remotes/origin/HEAD; head_plan
[ "$RC" = 0 ] && grep -q '기준점: origin/main → 공통 조상' <<< "$OUT" && grep -q '작업 tests/smoke-one.sh' <<< "$OUT" && ! grep -q '작업 tests/smoke-two.sh' <<< "$OUT" \
  && ok "41: origin/HEAD 없음 → origin/main 기준, smoke-one 만" || fail "41: 없음 — $OUT"
git -C "$CASE" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/gone; head_plan
[ "$RC" = 0 ] && grep -q '전체로 전환: 기준점을 찾을 수 없다: origin/gone' <<< "$OUT" && ok "41: 끊긴 심볼릭 origin/HEAD → 전체" || fail "41: 끊긴 심볼릭 — $OUT"

# 원격 기준은 첫 커밋, 같은 이름의 로컬 브랜치·태그는 두 번째 커밋이다. 짧은 이름을 다시 조회하면 smoke-two가 빠진다.
git -C "$CASE" update-ref --no-deref refs/remotes/origin/HEAD "$(
  git -C "$CASE" rev-parse refs/remotes/origin/trunk
)" && git -C "$CASE" update-ref refs/heads/origin/HEAD HEAD || fail "41: 직접 참조 대조 준비 실패"
head_plan
[ "$RC" = 0 ] && both && grep -q '실행 프로파일 affected' <<< "$OUT" && ok "41: 원격 HEAD 직접 참조를 같은 이름의 로컬 브랜치보다 우선" || fail "41: 직접 참조 이름 충돌 — $OUT"
# origin/main은 두 번째 커밋이다. 원격 HEAD 조회가 실패하면 그쪽으로 대체하지 않는다.
fake_tool git "if [ \"\$*\" = 'rev-parse --verify -q refs/remotes/origin/HEAD' ]; then exit 128; fi
exec $(printf %q "$(command -v git)") \"\$@\""
PATH="$CASE/fakebin:$PATH" head_plan
[ "$RC" = 0 ] && both && grep -q '실행 프로파일 full' <<< "$OUT" && grep -q 'git rev-parse exit 128' <<< "$OUT" \
  && ok "41: 직접 참조 확인 오류 → 전체" || fail "41: 직접 참조 확인 오류 — $OUT"
git -C "$CASE" update-ref --no-deref -d refs/remotes/origin/HEAD &&
  git -C "$CASE" update-ref refs/remotes/origin/main "$(git -C "$CASE" rev-parse refs/remotes/origin/trunk)" &&
  git -C "$CASE" update-ref refs/tags/origin/main HEAD || fail "41: 대체 기준 대조 준비 실패"
head_plan
[ "$RC" = 0 ] && both && grep -q '실행 프로파일 affected' <<< "$OUT" && ok "41: 원격 main을 같은 이름의 태그보다 우선" || fail "41: 대체 기준 이름 충돌 — $OUT"
git -C "$CASE" update-ref -d refs/remotes/origin/main || fail "41: 원격 main 제거 실패"
head_plan
[ "$RC" = 0 ] && both && grep -q '실행 프로파일 full' <<< "$OUT" && ok "41: 원격 기준 없이 로컬 이름만 있으면 전체" || fail "41: 원격 기준 없음 — $OUT"

# ---- 42. 실제 스모크의 사례 선언 — native-continuation 의 C11 은 C10 과 한 본문이라 같은 묶음으로 고를 수 있다
new_case real-shards
cp "$(dirname "$SRC")/smoke-native-continuation.sh" "$(dirname "$SRC")/case-select.sh" "$CASE/tests/"
for c in C10 C11; do
  (cd "$CASE" && bash tests/run-smokes.sh --plan "smoke-native-continuation:$c" > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
  [ "$RC" = 0 ] && grep -qx '  작업 tests/smoke-native-continuation.sh@C8+C9+C10+C11' <<< "$OUT" && ok "42: $c 선택 → C10·C11 묶음" || fail "42: $c 선택 — exit $RC — $OUT"
done

# ---- 43. 엄격한 선택자 — safety 사례는 smoke-change.sh 에만 있고, 'smoke-change' 는 smoke-change-txn.sh 의 이름에도 들어 있다
new_case strict
shard_smoke smoke-change.sh 'safety | rest' 'if smoke_case safety; then touch "$PIDS/ran-safety"; smoke_case_done safety; fi
if smoke_case rest; then touch "$PIDS/ran-rest"; smoke_case_done rest; fi'
smoke smoke-change-txn.sh 'touch "$PIDS/ran-txn"'; smoke smoke-plain.sh 'touch "$PIDS/ran-plain"'
strict() { (cd "$CASE" && bash tests/run-smokes.sh --strict-selectors "$@" > out.txt 2> err.txt); RC=$?; OUT="$(cat "$CASE/out.txt" "$CASE/err.txt")"; }
strict_plan() { strict --plan --json "$@"; PLAN="$(cat "$CASE/out.txt")"; }
nothing_ran() { [ -z "$(ls "$CASE/pids")" ]; }
strict smoke-change:safety
[ "$RC" = 125 ] && nothing_ran && grep -q 'tests/smoke-change.sh:safety' <<< "$OUT" && ok "43: 부분 이름 smoke-change:safety → 125, 정확한 표기를 알려 주고 실행 안 함" || fail "43: 부분 이름 — exit $RC — $OUT"
strict_plan smoke-change:safety
[ "$RC" = 125 ] && jq -e '.jobs == [] and (.errors | length) == 1 and .errors[0].code == "NOT_EXACT" and .errors[0].selector == "smoke-change:safety" and (.errors[0].candidates | index("tests/smoke-change.sh:safety") != null)' <<< "$PLAN" > /dev/null \
  && ok "43: 계획도 같은 진단(NOT_EXACT)" || fail "43: 계획 진단 — exit $RC — $PLAN"
strict_plan tests/smoke-change.sh:safety
[ "$RC" = 0 ] && jq -e '[.jobs[].id] == ["tests/smoke-change.sh@safety"] and .errors == [] and .strict == true' <<< "$PLAN" > /dev/null && nothing_ran && ok "43: 정확한 경로 → 그 묶음 하나, 계획은 실행하지 않음" || fail "43: 정확한 경로 계획 — exit $RC — $PLAN"
strict tests/smoke-change.sh:safety
[ "$RC" = 0 ] && [ "$(ls "$CASE/pids")" = ran-safety ] && ok "43: 실행도 safety 묶음만(txn·rest 미실행)" || fail "43: 정확한 경로 실행 — exit $RC, $(ls "$CASE/pids") — $OUT"
jq -e '.caller == null' "$(logs_of)/run.json" > /dev/null || fail "43: 직접 돌린 실행의 caller 가 null 이 아님"
new_case strict-caller
smoke smoke-caller.sh 'printf "%s" "${FEATURE_TEST_RUN-unset}" > "$PIDS/caller"'
FEATURE_TEST_RUN=runner:units/01/targeted-test-01.log strict smoke-caller.sh
[ "$RC" = 0 ] && [ "$(cat "$CASE/pids/caller")" = unset ] && jq -e '.caller == "runner:units/01/targeted-test-01.log"' "$(logs_of)/plan.json" > /dev/null && jq -e '.caller == "runner:units/01/targeted-test-01.log"' "$(logs_of)/run.json" > /dev/null \
  && ok "43: 부른 쪽은 plan.json·run.json 에 남고 스모크에는 전달되지 않음" || fail "43: caller 기록 — exit $RC — $OUT"
smoke smoke-bad.sh "$FAIL_BODY"; strict smoke-bad.sh smoke-caller.sh
[ "$RC" = 1 ] && grep -qF 'bash tests/run-smokes.sh --strict-selectors tests/smoke-bad.sh' <<< "$OUT" && grep -q '^실패 종류: \[일반 실패\] tests/smoke-bad.sh$' <<< "$OUT" \
  && ok "43: 실패한 작업의 재현 명령은 정확한 선택자, 끝에 실패 종류" || fail "43: 재현 명령·실패 종류 — exit $RC — $OUT"
CASE="$WORK/strict"; rm -f "$CASE/pids"/*
strict_plan tests/smoke-change.sh:safety smoke-change.sh:safety tests/smoke-plain.sh
[ "$RC" = 0 ] && jq -e '([.jobs[].id] | sort) == ["tests/smoke-change.sh@safety", "tests/smoke-plain.sh"]' <<< "$PLAN" > /dev/null && ok "43: 같은 작업을 두 번 골라도 한 번" || fail "43: 중복 선택자 — exit $RC — $PLAN"
strict tests/smoke-plain.sh smoke-nope tests/smoke-plain.sh:x tests/smoke-change.sh:nope tests/smoke-change.sh:
[ "$RC" = 125 ] && nothing_ran && ok "43: 정상 선택자와 섞여도 아무것도 실행하지 않음" || fail "43: 혼합 — exit $RC, $(ls "$CASE/pids") — $OUT"
strict_plan tests/smoke-plain.sh smoke-nope tests/smoke-plain.sh:x tests/smoke-change.sh:nope tests/smoke-change.sh:
[ "$RC" = 125 ] && jq -e '[.errors[] | [.selector, .code]] == [["smoke-nope","NO_MATCH"],["tests/smoke-plain.sh:x","CASE_NOT_SPLIT"],["tests/smoke-change.sh:nope","CASE_NOT_FOUND"],["tests/smoke-change.sh:","EMPTY_CASE"]]' <<< "$PLAN" > /dev/null \
  && ok "43: 잘못된 선택자를 모두 모아 원인별로 알림" || fail "43: 진단 목록 — exit $RC — $PLAN"
strict_plan; [ "$RC" = 125 ] && jq -e '[.errors[].code] == ["NO_SELECTORS"]' <<< "$PLAN" > /dev/null && ok "43: 선택자 없는 엄격 실행 → 125" || fail "43: 선택자 없음 — exit $RC — $PLAN"
strict_plan --bogus tests/smoke-plain.sh; [ "$RC" = 125 ] && jq -e '[.errors[].code] == ["OPTION_INVALID"]' <<< "$PLAN" > /dev/null && ok "43: 알 수 없는 옵션 → 125, JSON 진단" || fail "43: 옵션 오류 — exit $RC — $PLAN"
strict_plan 'tests/smoke-change.sh:safety rest'; [ "$RC" = 125 ] && jq -e '[.errors[].code] == ["INVALID"]' <<< "$PLAN" > /dev/null && ok "43: 공백으로 이은 사례 → 125" || fail "43: 공백 사례 — exit $RC — $PLAN"
strict 'smoke-plain.sh; touch pids/injected'
[ "$RC" = 125 ] && nothing_ran && ok "43: 셸 문자가 든 선택자를 해석하지 않음" || fail "43: 셸 문자 — exit $RC, $(ls "$CASE/pids") — $OUT"
(cd "$CASE" && bash tests/run-smokes.sh smoke-change:rest > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 1 ] && nothing_ran && grep -q '사례 선택 실패' <<< "$OUT" && ok "43: 엄격하지 않은 실행의 거부(exit 1)는 그대로" || fail "43: 기존 거부 — exit $RC — $OUT"
(cd "$CASE" && bash tests/run-smokes.sh smoke-change > out.txt 2>&1); RC=$?; OUT="$(cat "$CASE/out.txt")"
[ "$RC" = 0 ] && [ -e "$CASE/pids/ran-txn" ] && [ -e "$CASE/pids/ran-rest" ] && [ ! -e "$CASE/pids/ran-plain" ] && ok "43: 엄격하지 않은 부분 이름은 종전대로 둘 다 실행" || fail "43: 기존 부분 이름 — exit $RC — $OUT"

echo "----"
[ "$fails" = 0 ] || { echo "실패 $fails (작업 디렉터리: $WORK)"; exit 1; }
echo "smoke-run-smokes-plan: 모두 통과"
