#!/usr/bin/env bash
# =============================================================
# 스모크: 설정 픽스처(tests/config-fixture.sh) — 스킬 사본의 config.sh 를 배포 템플릿으로 바꾸는 reset·값을 채우는 setter·템플릿 읽기. 모델 호출 0회
# 파일 경로: tests/smoke-config-fixture.sh
# 사용법: bash tests/smoke-config-fixture.sh
#
# 사례:
#   S1. setter 줄 모양 — 일반·앞 공백·export·앞 공백 export·줄 없음·같은 이름 여러 줄·뒤의 재대입(${X:-…}) 모두 source 한 값이 정한 값, 다른 줄은 그대로.
#       이름·값 쌍 여럿을 한 번에 바꾼다
#   S2. setter 검증 — 끝 명령 false(source 실패)·대입 전 exit 0(도중 종료)·읽기 전용 선언(값 불일치)·짝이 안 맞는 인자는 실패하고 호출한 셸을 끝낸다
#       (다음 줄을 따로 실행해 확인한다 — 실패 반환만으로는 통과하지 못한다). 바꾸는 도중의 파일은 source 하지 않는다(아직 안 바꾼 값의 명령 치환 미실행).
#       정상 대입은 성공하고 셸이 계속된다
#   S3. reset — 사용자가 채운 사본(CHANGE_ME 설정·템플릿의 다른 설정·맨 명령 줄의 명령 실행, NTFY_TOPIC 기본값, 템플릿에 없는 export 줄)을 HEAD 템플릿과
#       바이트까지 같게 바꾼다. reset·뒤이은 setter·source 어디서도 사용자 명령이 실행되지 않고 NTFY_TOPIC 은 빈 값이다. 이 저장소 작업 트리의 config.sh 사본도 같다
#   S4. 템플릿 — 작업 트리의 config.sh 를 바꿔도 템플릿·reset 은 HEAD 의 것을 쓴다. git 저장소가 아니면 reset 이 실패하고 호출한 셸을 끝내며 파일은 그대로다
#   S5. 부작용 — 모든 사례가 끝난 뒤, 설정 파일의 상대 경로 파일이 실행 위치·저장소 루트·호출 위치·설정 위치 어디에도 없다
#   S7. reset 은 템플릿 뒤에 BASELINE_CHECK="0" 을 넣는다 — 작업 트리 템플릿의 기본값(1)을 HEAD 로 둔 저장소에서도 픽스처는 0 이다(S3·S4·S6 의 기대값도 이 한 줄만 다르다)
#   S8. 복사 검사 — 스킬 폴더를 통째로 복사하는 tests/*.sh 는 같은 문장이나 바로 다음 문장에서 reset(또는 config.sh 전체 덮어쓰기)을 한다. 빠뜨린 파일은 이름과 줄이 나온다
#   S9. 사용자 config.sh 에 알림 토픽과 명령 치환이 있어도 smoke-contract-change(준비는 contract-change-fixture.sh)·-txn·native-pipeline 의 준비 구간이 만든 사본에는 그 줄이 없고 명령도 실행되지 않는다
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/config-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-smoke-config-fixture-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
LAUNCH="$PWD"
SIDE="smoke-config-fixture-side-$$"   # 설정 파일이 상대 경로로 만드는 파일 — 이름이 겹치는 기존 파일을 덮지 않게 실행마다 다르다
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
values() { # file(절대 경로) names… → 임시 디렉터리에서 깨끗한 셸로 source 한 값
  local dir; dir="$(mktemp -d "$TMP/values-XXXXXX")" || return 1
  (cd "$dir" && env -i bash -c 'source "$1" > /dev/null 2>&1; shift; for n in "$@"; do printf "%s=%s\n" "$n" "${!n-unset}"; done' _ "$@")
}

# ===== S1 =====
shape() { # name lines… → 그 줄들로 만든 설정에서 X 를 CHANGE_ME 로
  local cfg="$TMP/s1-$1.cfg"; shift
  printf '%s\n' 'PATH_LIKE="keep"' "$@" > "$cfg"
  config_fixture_set "$cfg" X CHANGE_ME
  [ "$(values "$cfg" X PATH_LIKE)" = "$(printf 'X=CHANGE_ME\nPATH_LIKE=keep')" ] || fail "S1: $(basename "$cfg") 에서 값이 다름: $(tr '\n' '|' < "$cfg")"
}
shape plain 'X="1"'
shape indented '  X="1"'
shape export 'export X="1"'
shape indented-export '  export X="1"'
shape absent
shape duplicated 'X="1"' 'X="2"'
shape reassigned 'X="1"' 'Y="2"' 'X="${X:-3}"'
printf '%s\n' 'X="1"' '  export Y="2"' 'PATH_LIKE="keep"' > "$TMP/s1-multi.cfg"
config_fixture_set "$TMP/s1-multi.cfg" X a Y b Z c
[ "$(values "$TMP/s1-multi.cfg" X Y Z PATH_LIKE)" = "$(printf 'X=a\nY=b\nZ=c\nPATH_LIKE=keep')" ] || fail "S1: 여러 쌍을 한 번에 맞추지 못함: $(tr '\n' '|' < "$TMP/s1-multi.cfg")"
pass "S1: 줄 모양 일곱 가지 모두 source 한 값이 CHANGE_ME, 다른 줄은 그대로, 여러 쌍도 한 번에"

# ===== S2 =====
mkdir -p "$TMP/caller" "$TMP/s2"
rejects() { # name lines… → X 를 CHANGE_ME 로 맞추지 못해 setter 가 실패하고, 호출한 셸이 따로 실행한 다음 줄에 가지 않는다
  local cfg="$TMP/s2/$1.cfg" out="$TMP/s2/$1.out" rc=0; shift
  printf '%s\n' "$@" > "$cfg"
  (cd "$TMP/caller"; config_fixture_set "$cfg" X CHANGE_ME; echo continued) > "$out" 2>&1 || rc=$?
  [ "$rc" != 0 ] && ! grep -q continued "$out" || fail "S2: $(basename "$cfg") 를 맞추지 못했는데 셸이 계속됨(rc $rc): $(cat "$out")"
  grep -q '맞추지 못함' "$out" || fail "S2: $(basename "$cfg") 실패 사유가 출력되지 않음"
}
rejects trailing-false 'X="1"' 'false'
rejects exit-before 'exit 0' 'X="1"'
rejects readonly 'readonly X="1"'
printf 'X="1"\n' > "$TMP/s2/odd.cfg"; rc=0
(config_fixture_set "$TMP/s2/odd.cfg" X CHANGE_ME Y; echo continued) > "$TMP/s2/odd.out" 2>&1 || rc=$?
[ "$rc" != 0 ] && ! grep -q continued "$TMP/s2/odd.out" && grep -q '사용법' "$TMP/s2/odd.out" && [ "$(cat "$TMP/s2/odd.cfg")" = 'X="1"' ] \
  || fail "S2: 짝이 안 맞는 인자를 받고도 셸이 계속되거나 파일이 바뀜(rc $rc): $(cat "$TMP/s2/odd.out")"
PARTIAL_MARK="$TMP/s2/partial-ran"
printf '%s\n' 'X="1"' "Y=\"\$(printf ran >> '$PARTIAL_MARK')\"" > "$TMP/s2/partial.cfg"
config_fixture_set "$TMP/s2/partial.cfg" X a Y b
[ ! -e "$PARTIAL_MARK" ] || fail "S2: 바꾸는 도중의 파일을 source 해 아직 안 바꾼 Y 의 명령 치환이 실행됨"
[ "$(values "$TMP/s2/partial.cfg" X Y)" = "$(printf 'X=a\nY=b')" ] || fail "S2: 여러 쌍 대입의 값이 다름"
printf '%s\n' 'X="1"' "echo side > $SIDE" > "$TMP/s2/relative.cfg"
out="$(cd "$TMP/caller"; config_fixture_set "$TMP/s2/relative.cfg" X CHANGE_ME; echo continued)"
[ "$out" = continued ] || fail "S2: 정상 대입 뒤 셸이 계속되지 않음: $out"
[ "$(values "$TMP/s2/relative.cfg" X)" = X=CHANGE_ME ] || fail "S2: 정상 대입의 값이 다름"
pass "S2: source 실패·도중 종료·값 불일치·짝 없는 인자는 실패하고 셸을 끝냄, 도중 상태는 source 안 함, 정상 대입은 성공"

# ===== S3 =====
config_fixture_template > "$TMP/template.cfg" || fail "S3: 배포 설정 템플릿을 읽지 못함"
# reset 은 템플릿 뒤에 BASELINE_CHECK="0" 을 넣는다(템플릿 기본값과 무관) — 기대값은 템플릿에서 그 줄만 바꾼 것이다
pin_baseline() { awk '{ s = $0; sub(/^[[:space:]]*/, "", s); sub(/^export[[:space:]]+/, "", s) }
  index(s, "BASELINE_CHECK=") == 1 { print "BASELINE_CHECK=\"0\""; found = 1; next } { print } END { if (!found) print "BASELINE_CHECK=\"0\"" }' "$1"; }
pin_baseline "$TMP/template.cfg" > "$TMP/template-pinned.cfg" || fail "S3: 기대 사본을 만들지 못함"
USER_MARK="$TMP/s3-user-ran"
cfg="$TMP/s3.cfg"
printf '%s\n' '# 사용자 설정' \
  "  TEST_CMD=\"\$(printf test >> '$USER_MARK')\"" \
  "  export LINT_CMD=\"\$(printf lint >> '$USER_MARK')\"" \
  "  CLAUDE_BIN=\"\$(printf bin >> '$USER_MARK')\"" \
  "printf bare >> '$USER_MARK'" \
  'NTFY_TOPIC="${NTFY_TOPIC:-fixture-demo}"' \
  "echo side > $SIDE" \
  'PATH="/nonexistent"' '  export MY_OWN=1' > "$cfg"
(cd "$TMP/caller" && config_fixture_reset "$cfg") || fail "S3: reset 실패"
cmp -s "$cfg" "$TMP/template-pinned.cfg" || fail "S3: reset 뒤 사본이 HEAD 템플릿(+BASELINE_CHECK=0)과 다름: $(diff "$TMP/template-pinned.cfg" "$cfg" | head -5 | tr '\n' '|')"
config_fixture_set "$cfg" TEST_CMD true LINT_CMD true CLAUDE_BIN /fixture/claude
[ "$(values "$cfg" TEST_CMD LINT_CMD CLAUDE_BIN NTFY_TOPIC MY_OWN BASELINE_CHECK)" = "$(printf 'TEST_CMD=true\nLINT_CMD=true\nCLAUDE_BIN=/fixture/claude\nNTFY_TOPIC=\nMY_OWN=unset\nBASELINE_CHECK=0')" ] \
  || fail "S3: reset·setter 뒤 값이 다름: $(values "$cfg" TEST_CMD LINT_CMD CLAUDE_BIN NTFY_TOPIC MY_OWN BASELINE_CHECK | tr '\n' '|')"
[ ! -e "$USER_MARK" ] || fail "S3: reset·setter·source 중 사용자 명령이 실행됨: $(cat "$USER_MARK")"
cp "$PROJECT_SRC/.claude/skills/feature/config.sh" "$TMP/worktree.cfg" && config_fixture_reset "$TMP/worktree.cfg"
cmp -s "$TMP/worktree.cfg" "$TMP/template-pinned.cfg" || fail "S3: 작업 트리 config.sh 사본이 reset 뒤 HEAD 템플릿(+BASELINE_CHECK=0)과 다름"
pass "S3: reset 은 사용자 사본을 HEAD 템플릿으로 통째로 바꾸고, 사용자 명령·알림 토픽은 실행·전달되지 않음"

# ===== S4 =====
REPO="$TMP/repo"; mkdir -p "$REPO/tests" "$REPO/.claude/skills/feature"
cp "$PROJECT_SRC/tests/config-fixture.sh" "$REPO/tests/"
printf '%s\n' 'TEST_CMD="CHANGE_ME"' 'LINT_CMD="CHANGE_ME"' 'WORKER_MODEL="m"' > "$REPO/.claude/skills/feature/config.sh"
(cd "$REPO" && git init -q -b main && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm template) || fail "S4: 저장소 준비 실패"
printf '%s\n' '  TEST_CMD="user-test"' 'PATH="/x"' 'HOME="/x"' 'NEW_LOCAL="1"' > "$REPO/.claude/skills/feature/config.sh"
template="$(bash -c 'source "$1/tests/config-fixture.sh" && config_fixture_template' _ "$REPO")" || fail "S4: 템플릿을 읽지 못함"
[ "$template" = "$(printf '%s\n' 'TEST_CMD="CHANGE_ME"' 'LINT_CMD="CHANGE_ME"' 'WORKER_MODEL="m"')" ] || fail "S4: 템플릿이 HEAD 의 것이 아님: $template"
printf '%s\n' '  WORKER_MODEL="user"' '  TEST_CMD="user-test"' 'NEW_LOCAL="1"' > "$TMP/s4.cfg"
bash -c 'source "$1/tests/config-fixture.sh" && config_fixture_reset "$2"' _ "$REPO" "$TMP/s4.cfg" || fail "S4: reset 실패"
[ "$(cat "$TMP/s4.cfg")" = "$(printf '%s\n' 'TEST_CMD="CHANGE_ME"' 'LINT_CMD="CHANGE_ME"' 'WORKER_MODEL="m"' 'BASELINE_CHECK="0"')" ] || fail "S4: reset 이 HEAD 템플릿 통째(+BASELINE_CHECK=0)가 아님: $(tr '\n' '|' < "$TMP/s4.cfg")"
# 바깥이 Git 저장소여도 테스트 대상 디렉터리 자체는 저장소가 아니다.
mkdir -p "$REPO/plain/tests" && cp "$PROJECT_SRC/tests/config-fixture.sh" "$REPO/plain/tests/" && printf 'TEST_CMD="x"\n' > "$TMP/s4-plain.cfg"
out="$(bash -c 'source "$1/tests/config-fixture.sh"; config_fixture_reset "$2"; echo continued' _ "$REPO/plain" "$TMP/s4-plain.cfg" 2>&1)"
case "$out" in *continued*) fail "S4: git 저장소가 아닌데 reset 뒤 셸이 계속됨: $out";; esac
[ "$(cat "$TMP/s4-plain.cfg")" = 'TEST_CMD="x"' ] && [ ! -e "$TMP/s4-plain.cfg.tmp" ] || fail "S4: 템플릿을 못 읽었는데 파일이 바뀌거나 임시 파일이 남음"
pass "S4: 템플릿·reset 은 작업 트리가 아니라 HEAD 의 config.sh 기준, 템플릿을 못 읽으면 셸을 끝내고 파일은 그대로"

# ===== S5 =====
for dir in "$LAUNCH" "$PROJECT_SRC" "$TMP/caller" "$TMP/s2" "$TMP"; do
  [ ! -e "$dir/$SIDE" ] || fail "S5: 설정 파일의 상대 경로 파일이 $dir 에 생김"
done
pass "S5: 모든 사례 뒤 설정 파일의 상대 경로 부작용이 실행 위치·저장소 루트·호출·설정 위치에 없음"

# ===== S6: 설정 교체는 새 일반 파일을 쓰고 기존 고정 이름 파일 및 링크 대상을 보존한다 =====
printf '%s\n' 'X=unchanged' > "$TMP/original.cfg"
ln -s "$TMP/original.cfg" "$TMP/s6.cfg"
ln -s "$TMP/original.cfg" "$TMP/s6.cfg.tmp"
config_fixture_write "$TMP/s6.cfg" printf '%s\n' 'X=prepared' || fail "S6: 픽스처 쓰기 실패"
[ ! -L "$TMP/s6.cfg" ] && [ "$(cat "$TMP/s6.cfg")" = X=prepared ] || fail "S6: 픽스처가 일반 파일로 교체되지 않음"
config_fixture_set "$TMP/s6.cfg" X set
[ "$(values "$TMP/s6.cfg" X)" = X=set ] || fail "S6: setter 값이 다름"
config_fixture_reset "$TMP/s6.cfg"
cmp -s "$TMP/s6.cfg" "$TMP/template-pinned.cfg" && [ -L "$TMP/s6.cfg.tmp" ] && [ "$(cat "$TMP/original.cfg")" = X=unchanged ] \
  || fail "S6: 대상 파일이나 기존 임시 파일이 바뀜"
pass "S6: 픽스처·setter·reset 모두 링크 대상을 바꾸지 않음"

# ===== S7: 템플릿 기본값이 기준선 켜짐(1)이어도 reset 한 픽스처는 BASELINE_CHECK=0 이다 — 작업 트리 템플릿을 HEAD 로 둔 저장소에서 확인(커밋 전에도 증명) =====
REPO7="$TMP/repo7"; mkdir -p "$REPO7/tests" "$REPO7/.claude/skills/feature"
# 작업 트리 config.sh 는 사용자 값이 든 파일이라 source 하지 않는다 — HEAD 템플릿의 BASELINE_CHECK 줄만 작업 트리의 것으로 바꾼다
wt_line="$(grep -m1 '^BASELINE_CHECK=' "$PROJECT_SRC/.claude/skills/feature/config.sh")" || fail "S7: 작업 트리 템플릿에 BASELINE_CHECK 줄이 없음"
cp "$PROJECT_SRC/tests/config-fixture.sh" "$REPO7/tests/" \
  && awk -v l="$wt_line" '/^BASELINE_CHECK=/ { print l; next } { print }' "$TMP/template.cfg" > "$REPO7/.claude/skills/feature/config.sh" || fail "S7: 템플릿 준비 실패"
(cd "$REPO7" && git init -q -b main && git add -A && git -c user.email=smoke@test -c user.name=smoke commit -qm template) || fail "S7: 저장소 준비 실패"
[ "$(values "$REPO7/.claude/skills/feature/config.sh" BASELINE_CHECK)" = BASELINE_CHECK=1 ] || fail "S7: 작업 트리 템플릿의 기본값이 1 이 아님: $(values "$REPO7/.claude/skills/feature/config.sh" BASELINE_CHECK)"
printf 'BASELINE_CHECK="1"\n' > "$TMP/s7.cfg"
bash -c 'source "$1/tests/config-fixture.sh" && config_fixture_reset "$2"' _ "$REPO7" "$TMP/s7.cfg" || fail "S7: reset 실패"
[ "$(values "$TMP/s7.cfg" BASELINE_CHECK)" = BASELINE_CHECK=0 ] && [ "$(grep -c '^BASELINE_CHECK=' "$TMP/s7.cfg")" = 1 ] \
  || fail "S7: 기본값 1 템플릿에서 reset 한 픽스처가 BASELINE_CHECK=0 한 줄이 아님: $(grep -n 'BASELINE_CHECK' "$TMP/s7.cfg")"
pass "S7: 템플릿 기본값이 1 이어도 reset 픽스처는 BASELINE_CHECK=0 으로 고정"

# ===== S8 =====
unreset_copies() { # tests 디렉터리 → 작업 트리의 스킬을 복사하고 설정을 바꾸지 않은 문장(파일:줄)
  python3 - "$1" <<'PY'
import glob, os, re, sys
COPY = re.compile(r'(?:^|&&|\|\||[;({]|\bdo\b|\bthen\b)\s*(?:cp\s+(?:-\w+\s+)*-\w*[RraA]\w*|rsync\s+-\S+|ditto)\s+"?([^\s"]+)')
SKILL = re.compile(r'\.claude/skills/feature/?$')
TREE = re.compile(r'^\$\{?(?:PROJECT_SRC|ROOT|SOURCE_ROOT|root)\}?/\.claude(?:/skills)?/?\.?$')
ASSIGN = re.compile(r'^\s*(?:local\s+|export\s+)?(\w+)="?[^\s]*\.claude/skills/feature"?(?:\s|;|$)')
RESET = re.compile(r'config_fixture_reset|> *"[^"]*/config\.sh"')
for path in sorted(glob.glob(os.path.join(sys.argv[1], '*.sh'))):
    # 유료 회귀는 사용자 설정으로 돈다(config-fixture.sh 머리말)
    if re.fullmatch(r'(validator|reviewer|worker)-regression\.sh', os.path.basename(path)): continue
    text = open(path, encoding='utf-8').read()
    statements, start, buf = [], 0, ''
    for n, line in enumerate(text.split('\n'), 1):
        if not buf:
            if not line.strip() or line.lstrip().startswith('#'): continue
            start = n
        if line.endswith('\\'): buf += line[:-1] + ' '; continue
        statements.append((start, buf + line)); buf = ''
    names = {m.group(1) for _, s in statements for m in [ASSIGN.match(s)] if m} | {'SKILL_SRC'}
    for i, (n, s) in enumerate(statements):
        sources = [m.group(1) for m in COPY.finditer(s)]
        hit = any((SKILL.search(x) and not x.startswith('$TMP/')) or TREE.match(x) or x.strip('${}/.') in names for x in sources)
        near = s + '\n' + (statements[i + 1][1] if i + 1 < len(statements) else '')
        if hit and not RESET.search(near): print(f'{os.path.basename(path)}:{n}')
    if 'copytree(' in text and not RESET.search(text): print(f'{os.path.basename(path)}:copytree')
PY
}
found="$(unreset_copies "$PROJECT_SRC/tests")" || fail "S8: 복사 검사를 실행하지 못함"
[ -z "$found" ] || fail "S8: 스킬을 복사하고 config_fixture_reset 을 부르지 않는 곳: $(tr '\n' ' ' <<< "$found")"
S8="$TMP/s8"; mkdir -p "$S8"
printf '%s\n' 'SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"' 'cp -R "$SKILL_SRC" "$P/.claude/skills/feature" || fail "복사 실패"' 'CFG="$P/config"' 'config_fixture_reset "$CFG"' > "$S8/smoke-no-reset.sh"
printf '%s\n' 'SRC2="$PROJECT_SRC/.claude/skills/feature"' 'mkdir -p "$P" && cp -a "$SRC2" "$P/x"' 'echo next' > "$S8/smoke-other-name.sh"
printf '%s\n' 'cp -R "$PROJECT_SRC/.claude" "$P/.claude"' > "$S8/smoke-whole-tree.sh"
printf '%s\n' 'cp -R "$PROJECT_SRC/.claude/skills/feature" "$P/x" \' '  && config_fixture_reset "$P/x/config.sh"' 'cp -R "$SKILL_SRC" "$P/y"' 'config_fixture_reset "$P/y/config.sh"' > "$S8/smoke-reset.sh"
[ "$(unreset_copies "$S8" | paste -sd' ' -)" = 'smoke-no-reset.sh:2 smoke-other-name.sh:2 smoke-whole-tree.sh:1' ] || fail "S8: reset 이 없는 사본만 이름을 대지 않음: $(unreset_copies "$S8")"
pass "S8: 스킬을 복사하는 tests/*.sh 는 모두 설정을 바꾸고, 빠뜨린 파일은 이름이 나온다"

# ===== S9 =====
REPO9="$TMP/repo9"; SK9="$REPO9/.claude/skills/feature"; USER9="$TMP/s9-user-ran"
mkdir -p "$REPO9/tests" "$SK9/scripts/lib" "$REPO9/.claude/hooks"
cp "$PROJECT_SRC"/tests/{config-fixture,contract-fixture,case-select}.sh "$REPO9/tests/" && cp "$PROJECT_SRC/.claude/skills/feature/scripts/lib/runtime.sh" "$SK9/scripts/lib/" \
  && cp "$PROJECT_SRC/.claude/hooks/feature_native_agent.sh" "$REPO9/.claude/hooks/" && cp "$TMP/template.cfg" "$SK9/config.sh" || fail "S9: 저장소 준비 실패"
(cd "$REPO9" && git init -q -b main && git add -Af && git -c user.email=smoke@test -c user.name=smoke commit -qm template) || fail "S9: 커밋 실패"
{ cat "$TMP/template.cfg"; printf '%s\n' 'NTFY_TOPIC="s9-user-topic"' "  TEST_CMD=\"\$(printf s9-user >> '$USER9')\"" "printf s9-user >> '$USER9'"; } > "$SK9/config.sh"
for name in contract-change-fixture smoke-contract-change-txn smoke-native-pipeline; do
  end="$(grep -n 'rm -f "$CFG.bak"' "$PROJECT_SRC/tests/$name.sh" | head -1 | cut -d: -f1)"; [ -n "$end" ] || fail "S9: $name 의 준비 구간을 찾지 못함"
  { head -n "$end" "$PROJECT_SRC/tests/$name.sh"; printf '%s\n' 'cp "$CFG" "$S9_OUT"'; } > "$REPO9/tests/$name.sh"
  (cd "$TMP/caller" && S9_OUT="$TMP/s9-$name.cfg" bash "$REPO9/tests/$name.sh") > "$TMP/s9.log" 2>&1 && [ -s "$TMP/s9-$name.cfg" ] || fail "S9: $name 의 준비 구간 실패: $(cat "$TMP/s9.log")"
  ! grep -q s9-user "$TMP/s9-$name.cfg" || fail "S9: $name 의 사본에 사용자 줄이 남음: $(grep s9-user "$TMP/s9-$name.cfg")"
  [ "$(values "$TMP/s9-$name.cfg" NTFY_TOPIC)" = NTFY_TOPIC= ] || fail "S9: $name 의 사본에 알림 토픽이 있음"
  [ ! -e "$USER9" ] || fail "S9: $name 에서 사용자 명령이 실행됨"
done
pass "S9: 세 스모크의 준비 구간은 사용자 토픽·명령을 사본에 남기지 않고 실행하지도 않음"
