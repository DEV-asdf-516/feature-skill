#!/usr/bin/env bash
# =============================================================
# 스모크: 피처의 런타임 버전 결속(.agent-work/runtime.json)과 버전 선택(feature-skill entry · run · exec). 모델 호출·cargo 빌드 없음, 임시 홈·저장소·프로젝트
# 파일 경로: tests/smoke-feature-binding.sh
# 사용법: bash tests/run-smokes.sh smoke-feature-binding
#
# 두 버전 A·B 는 임시 소스 저장소의 커밋을 실제 update 로 설치한 것이고, B 는 Rust 런타임의 기능 세대가 하나 높다 — 아래 사례는 모두 세대가 다른 버전 사이에서 돈다. 모든 스크립트의 첫 줄에 "주 프로그램|자기 경로" 를 남기는 표식을 넣어, 어느 버전의 코드가 돌았는지 경로로 본다.
# 사례:
#   B1. 첫 실행이 기록을 만든다(내용·원본·manifest 해시). 이후 실행·--new·--new-review-attempt·--reapprove 는 바이트를 바꾸지 않는다
#   B2. 선택과 첫 실행 사이, worktree 생성 도중에 기본 버전이 바뀌어도 시작한 버전에 결속된다
#   B3. 같은 피처의 동시 첫 시작: 기록은 하나, 진 쪽은 RUNTIME_BINDING_MISMATCH. feature.json 만 있는 중단된 생성은 다음 시작이 결속한다
#   B4. 실패 코드(MISSING·INVALID·MISMATCH·VERSION_MISSING·VERSION_INVALID) — 러너의 모든 모드·단독 명령·entry/run/exec 에서 쓰기·모델 호출 없음. 안내된 update 가 같은 id 를 되살린다
#   B5. 동시 update·여러 피처의 동시 시작: 모든 피처가 완전한 한 버전에 결속되고 그 버전만 돌았다
#   S1. B 가 기본일 때 A 피처의 entry·run·exec·안내된 경로·worktree 안 실행·비용 조회·patch(연결된 원본 포함)·reapprove·finalize·재시도·진단은 A, 새 id 는 기본 버전. archive 가 결속을 보존한다
#   W1. WORK_DIR 을 바꾼 프로젝트: 지정한 경로의 worktree 안에서도 관례 경로에서도 결속된 A 를 고르고, 기록만 사라지면 어느 위치에서도 기본 버전으로 대신하지 않는다
#   S2. 프로젝트 사본·초기화 안 된 저장소·저장소 밖·다른 저장소의 entry, 결속 없는 archive, 잘못된 exec 이름
#   S3. native 요청·이어가기 기록의 runtime_id, 기록된 러너 경로, 압축 복구의 명령, 후속 대기의 버전 검증
#   L1. live 뷰어는 결속 버전의 것이고 잠금은 피처 worktree 에 둔다
# =============================================================
set -u
unset FEATURE_PROJECT_ROOT FEATURE_ORIGIN_ROOT FEATURE_CONFIG_QUERY_ONLY_PID FEATURE_LIVE_TEE CLAUDE_PID CLAUDE_CODE_SESSION_ID CLAUDE_PROJECT_DIR WORK_DIR FEATURE_WORKTREE_PARENT FEATURE_BRANCH_PREFIX \
  FEATURE_BOOTSTRAP_DEBUG_HOOK FEATURE_SKILL_DEBUG_HOOK FEATURE_SKILL_DEBUG_AT FEATURE_NATIVE_CONTINUATION FEATURE_NATIVE_DEFER_PRINT NTFY_TOPIC
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$PROJECT_SRC/tests/runtime-fixture.sh"
source "$PROJECT_SRC/tests/shared-layout-fixture.sh"
source "$PROJECT_SRC/tests/contract-fixture.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-feature-binding-XXXXXX")" && TMP="$(cd "$TMP" && pwd -P)" || exit 1
trap 'shared_layout_remove "$TMP"' EXIT
shared_layout_home "$TMP/user" || exit 1
fail() { echo "[SMOKE FAIL] $*" >&2; [ ! -f "$TMP/out" ] || tail -20 "$TMP/out" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
STORE="$FEATURE_SKILL_HOME"; W="$TMP/world"; PROJ="$W/proj"; LAUNCHER="$STORE/bin/feature-skill"
mkdir -p "$W" "$TMP/bin"
export CALLS="$TMP/calls" MARKS="$TMP/marks" SHARED_LAYOUT_VIEWER_LOG="$TMP/viewer"
: > "$CALLS"; : > "$MARKS"; : > "$SHARED_LAYOUT_VIEWER_LOG"
for cli in claude codex; do printf '#!/bin/sh\necho "%s $*" >> "$CALLS"\nexit 1\n' "$cli" > "$TMP/bin/$cli"; chmod +x "$TMP/bin/$cli"; done
export PATH="$TMP/bin:$PATH"

# ---- 소스 저장소와 두 버전
SOURCE="$TMP/source"
shared_layout_source "$SOURCE" && git init -q -b main "$SOURCE" || fail "소스 준비 실패"
while IFS= read -r script; do
  awk 'NR == 2 { print "[ -z \"${MARKS:-}\" ] || echo \"$0|${BASH_SOURCE[0]}\" >> \"$MARKS\"" } { print }' "$script" > "$TMP/marked" && cat "$TMP/marked" > "$script" || fail "표식을 넣지 못함: $script"
done < <(find "$SOURCE/.claude/skills/feature/scripts" -name '*.sh'; echo "$SOURCE/feature-live")
_shared_layout_commit "$SOURCE" A "2026-01-01T00:00:00+00:00" && echo "버전 B" >> "$SOURCE/.claude/skills/feature/SKILL.md" && shared_layout_generation "$SOURCE" "$TMP/runtime-b" \
  && _shared_layout_commit "$SOURCE" B "2026-01-02T00:00:00+00:00" || fail "소스 커밋 실패"
manage() { (shared_layout_manage "$@"); }
for ref in A B; do
  [ "$ref" = A ] && runtime="$FEATURE_SMOKE_RUNTIME_DIR" || runtime="$TMP/runtime-b"
  manage "$SOURCE/.claude/skills/feature/scripts/feature-skill.sh" update --source "$SOURCE" --runtime-dir "$runtime" "$ref" > "$TMP/out" 2>&1 || fail "버전 $ref 설치 실패"
done
VA="$(release_version_id "$(git -C "$SOURCE" rev-parse A)")"; VB="$(release_version_id "$(git -C "$SOURCE" rev-parse B)")"; A="$STORE/versions/$VA"; B="$STORE/versions/$VB"
default_to() { manage "$LAUNCHER" rollback "$1" > "$TMP/switch.out" 2>&1 || fail "기본 버전 전환 실패: $(cat "$TMP/switch.out")"; }
shared_layout_project "$PROJ" "$A" || fail "프로젝트 준비 실패"
CFG="$PROJ/.claude/feature/config.sh"

if stat -c %Y / >/dev/null 2>&1; then
  STAT=(-c '%Y %a %n'); STAT_MODE=(-c '%a')
else
  STAT=(-f '%m %Lp %N'); STAT_MODE=(-f '%Lp')
fi
file_mode() { stat "${STAT_MODE[@]}" "$1"; }
digest() { (cd "$1" && { find . -path '*/.git' -prune -o -exec stat "${STAT[@]}" {} + ; find . -path '*/.git' -prune -o -type f -exec shasum -a 256 {} + ; } | LC_ALL=C sort | shasum -a 256); }
run_in() { # cwd cmd… → RC, 출력 $TMP/out, 표식 $MARKS
  local cwd="$1"; shift
  : > "$MARKS"; RC=0
  (cd "$cwd" && "$@") > "$TMP/out" 2>&1 < /dev/null || RC=$?
}
ran() { # label version-dir — 관리 명령(버전 선택) 뒤에 돈 프로그램이 있고 전부 그 버전의 것인가
  local programs; programs="$(awk -F'|' '$1 !~ /\/feature-skill\.sh$/' "$MARKS")"
  [ -n "$programs" ] && ! grep -qvE "^[^|]*\|$2/" <<< "$programs" || fail "$1: $(basename "$2") 만 돌지 않음: $(sort -u <<< "$programs" | head -5)"
}
bytes() { shasum -a 256 < "$1/.agent-work/runtime.json"; }
bound_to() { [ "$(jq -r .runtime_id "$1/.agent-work/runtime.json" 2>/dev/null)" = "$2" ]; }
tree_of() { printf '%s/proj-feature-%s\n' "$W" "$1"; }
mark_done() { # worktree version-dir — 모델 없이 DONE 의 파일 수준 의미를 만든다(tests/smoke-feature-worktree.sh 와 같은 방식)
  (cd "$1" && source "$2/scripts/lib/bootstrap.sh" && compute_approval_fingerprint > "$WORK_DIR/approved.fingerprint") || fail "승인 지문 계산 실패: $1"
  jq -n '{version:1, stage:"done", status:"DONE", reason:null, detail:"smoke", test_retries:0, stale_count:0, updated_at:"", history:[]}' > "$1/.agent-work/run-state.json"
}

# ===== B1 =====
default_to "$VA"
run_in "$PROJ" bash "$LAUNCHER" run --feature a1
WA="$(tree_of a1)"
[ "$RC" = 3 ] && grep -q DESIGN_MISSING "$TMP/out" || fail "B1: 첫 실행이 DESIGN_MISSING 으로 끝나지 않음(rc $RC)"
ran "B1(첫 실행)" "$A"
jq -e --arg id "$VA" --arg c "$(git -C "$SOURCE" rev-parse A)" --arg s "$(shasum -a 256 < "$A/release-manifest.json" | awk '{print $1}')" --arg o "$PROJ" \
  '.version == 1 and .runtime_id == $id and .commit == $c and .manifest_sha256 == $s and .origin_root == $o and (.created_at | length > 0)' "$WA/.agent-work/runtime.json" >/dev/null || fail "B1: 기록의 내용이 다름: $(cat "$WA/.agent-work/runtime.json")"
[ -z "$(ls "$WA/.agent-work" | grep 'runtime.json.')" ] && [ ! -e "$PROJ/.agent-work/runtime.json" ] || fail "B1: 임시 파일이 남았거나 원본에 결속이 생김"
default_to "$VB"; a1_bytes="$(bytes "$WA")"
for args in "" "--new" "--new-review-attempt" "--contract-impact"; do
  # shellcheck disable=SC2086 # 인자 문자열을 나눈다
  run_in "$PROJ" bash "$LAUNCHER" run --feature a1 $args
  case "$args" in --contract-impact) [ "$RC" = 0 ] ;; *) [ "$RC" = 3 ] ;; esac || fail "B1: 재실행 '$args' 의 종료 코드 $RC"
  [ "$(bytes "$WA")" = "$a1_bytes" ] || fail "B1: 재실행 '$args' 가 결속을 바꿈"
  ran "B1(재실행 '$args')" "$A"
done
[ -n "$(find "$WA/.agent-work/archive" -name run-state.json)" ] && [ -z "$(find "$WA/.agent-work/archive" -name 'runtime.json' -o -name feature.json)" ] || fail "B1: --new 가 산출물을 옮기지 않았거나 결속·feature.json 을 옮김"
pass "B1: 첫 실행이 실행 중인 버전을 기록하고, 재실행·--new·--new-review-attempt·--contract-impact 는 A 로 돌며 바이트를 바꾸지 않는다"

# ===== B2 =====
run_in "$PROJ" bash "$LAUNCHER" entry --feature b2
[ "$RC" = 0 ] && [ "$(sed -n 's/^skill_dir=//p' "$TMP/out")" = "$B" ] || fail "B2: 새 피처의 entry 가 기본 버전 B 가 아님(rc $RC)"
chosen="$(sed -n 's/^skill_dir=//p' "$TMP/out")"; default_to "$VA"
run_in "$PROJ" bash "$chosen/scripts/feature-run.sh" --feature b2
[ "$RC" = 3 ] && bound_to "$(tree_of b2)" "$VB" || fail "B2: 선택 뒤에 기본 버전이 바뀌자 다른 버전에 결속됨(rc $RC)"
run_in "$PROJ" env FEATURE_BOOTSTRAP_DEBUG_HOOK="MARKS= bash '$LAUNCHER' rollback '$VB' >/dev/null" bash "$LAUNCHER" run --feature b2-mid
[ "$RC" = 3 ] && bound_to "$(tree_of b2-mid)" "$VA" && [ "$(readlink "$STORE/current")" = "versions/$VB" ] || fail "B2: worktree 생성 도중의 전환이 결속을 바꿈(rc $RC)"
ran "B2(도중 전환)" "$A"
pass "B2: 선택과 첫 실행 사이·worktree 생성 도중의 전환과 무관하게 시작한 버전에 결속된다"

# ===== B3 =====
create_in() { # version-dir worktree log — 그 버전의 binding_create 만 부른다
  (cd "$2" && MARKS= bash -c 'source "$1/scripts/lib/bootstrap.sh" && binding_create "$2"' _ "$1" "$2") > "$3" 2>&1 < /dev/null
}
T3="$(shared_layout_feature "$PROJ" b3 "$A")" || fail "B3: 준비 실패"
mkdir -p "$TMP/b3"; cp "$T3/.agent-work/feature.json" "$TMP/b3/"
interrupted() { # worktree 생성 직후에 끊긴 상태 — feature.json 만 남긴다
  mv "$T3/.agent-work" "$TMP/b3/state-$RANDOM-$RANDOM" && mkdir "$T3/.agent-work" && cp "$TMP/b3/feature.json" "$T3/.agent-work/"
}
for round in 1 2 3 4 5 6; do
  interrupted
  create_in "$A" "$T3" "$TMP/b3/a.log" & pa=$!; create_in "$B" "$T3" "$TMP/b3/b.log" & pb=$!
  ra=0; wait "$pa" || ra=$?; rb=0; wait "$pb" || rb=$?
  case "$ra$rb" in 01) winner="$VA"; loser=b ;; 10) winner="$VB"; loser=a ;; *) fail "B3($round): 동시 생성의 결과가 하나가 아님(A $ra, B $rb): $(cat "$TMP/b3/a.log" "$TMP/b3/b.log")" ;; esac
  bound_to "$T3" "$winner" && grep -q 'RUNTIME_BINDING_MISMATCH' "$TMP/b3/$loser.log" && [ "$(ls "$T3/.agent-work" | paste -sd' ' -)" = "feature.json runtime.json" ] || fail "B3($round): 진 쪽이 MISMATCH 로 쓰기 없이 멈추지 않음"
done
interrupted
(cd "$PROJ" && MARKS= bash "$A/scripts/feature-run.sh" --feature b3) > "$TMP/b3/ra.log" 2>&1 < /dev/null & pa=$!
(cd "$PROJ" && MARKS= bash "$B/scripts/feature-run.sh" --feature b3) > "$TMP/b3/rb.log" 2>&1 < /dev/null & pb=$!
ra=0; wait "$pa" || ra=$?; rb=0; wait "$pb" || rb=$?
case "$ra$rb" in 31) winner="$VA"; loser="$TMP/b3/rb.log" ;; 13) winner="$VB"; loser="$TMP/b3/ra.log" ;; *) fail "B3: 동시 러너의 종료 코드 $ra/$rb: $(tail -3 "$TMP/b3/ra.log" "$TMP/b3/rb.log")" ;; esac
bound_to "$T3" "$winner" && grep -qE 'RUNTIME_BINDING_MISMATCH|러너가 이미 실행 중' "$loser" || fail "B3: 진 러너의 사유가 다름: $(tail -3 "$loser")"
interrupted
run_in "$PROJ" bash "$LAUNCHER" run --feature b3
[ "$RC" = 3 ] && bound_to "$T3" "$VB" || fail "B3: 중단된 생성을 다음 시작이 기본 버전에 결속하지 않음(rc $RC)"
interrupted; before="$(digest "$T3")"
run_in "$T3" bash "$B/scripts/native-agent-bridge.sh" discard x
[ "$RC" = 1 ] && grep -q 'pending native 요청이 없다' "$TMP/out" && [ "$(digest "$T3")" = "$before" ] || fail "B3: 대조만 하는 명령이 중단된 생성에 결속을 만듦(rc $RC)"
pass "B3: 동시 첫 시작은 완전한 기록 하나만 남기고 진 쪽은 멈춘다, 중단된 생성은 다음 시작이 결속한다"

# ===== B4 =====
refused() { # label cwd code-regex cmd… — exit 1 + 코드, 프로젝트·저장소 불변, 모델 호출 없음
  local label="$1" cwd="$2" code="$3" before; shift 3
  before="$(digest "$W") $(digest "$STORE")"
  run_in "$cwd" "$@"
  [ "$RC" = 1 ] && grep -qE "^\[FAIL\] $code" "$TMP/out" || fail "$label: exit 1 [$code] 이 아님(rc $RC)"
  [ "$(digest "$W") $(digest "$STORE")" = "$before" ] || fail "$label: 거부했는데 프로젝트나 저장소가 바뀜"
  [ ! -s "$CALLS" ] || fail "$label: 모델 CLI 가 불렸다: $(cat "$CALLS")"
}
every_command() { # label code version-dir worktree id — 그 피처를 여는 러너의 모든 모드와 단독 명령
  local mode
  echo '{}' > "$TMP/decision.json"
  for mode in "" "--new" "--contract-show" "--contract-draft" "--cost-report" "--finalize" "--finalize-diagnose" "--apply-unapproved --plan" "--contract-impact" "--reapprove" "--new-review-attempt" "--record-decision $TMP/decision.json" "--review-resolution $TMP/decision.json"; do
    # shellcheck disable=SC2086
    refused "$1(러너 '$mode')" "$PROJ" "$2" bash "$3/scripts/feature-run.sh" --feature "$5" $mode
  done
  refused "$1(worktree 안의 러너)" "$4" "$2" bash "$3/scripts/feature-run.sh"
  refused "$1(합의 루프)" "$4" "$2" bash "$3/scripts/consensus-loop.sh" design
  refused "$1(리뷰 루프)" "$4" "$2" bash "$3/scripts/impl-review-loop.sh"
  refused "$1(브리지)" "$4" "$2" bash "$3/scripts/native-agent-bridge.sh" discard x
  refused "$1(App Server 도구)" "$4" "$2" bash "$3/scripts/codex-app-server.sh" status
  refused "$1(feature-patch)" "$PROJ" "$2" bash "$3/scripts/feature-patch.sh" --feature "$5"
}
via_launcher() { # label code worktree id
  refused "$1(entry)" "$PROJ" "$2" bash "$LAUNCHER" entry --feature "$4"
  refused "$1(patch entry)" "$PROJ" "$2" bash "$LAUNCHER" entry --skill feature-patch --feature "$4"
  refused "$1(run)" "$PROJ" "$2" bash "$LAUNCHER" run --feature "$4" --finalize
  refused "$1(worktree 안의 exec)" "$3" "$2" bash "$LAUNCHER" exec native-agent-bridge.sh discard x
}
every_command "B4 다른 버전" "RUNTIME_BINDING_MISMATCH: 이 피처는 런타임 $VA 에 .*bash $A/scripts/" "$B" "$WA" a1
record="$WA/.agent-work/runtime.json"; cp "$record" "$TMP/runtime.good"
restore() { cat "$TMP/runtime.good" > "$record"; }
mv "$record" "$TMP/runtime.moved"
every_command "B4 사라진 기록" "RUNTIME_BINDING_MISSING: $WA/.agent-work/runtime.json" "$A" "$WA" a1
via_launcher "B4 사라진 기록" "RUNTIME_BINDING_MISSING: $WA/.agent-work/runtime.json" "$WA" a1
mv "$TMP/runtime.moved" "$record"
# 기록을 읽지 못하면 원본도 정할 수 없다 — worktree 안에서 시작한 명령은 경로 확정이 먼저 멈춘다
printf 'not json' > "$record"
for mode in "" "--cost-report" "--finalize"; do
  # shellcheck disable=SC2086
  refused "B4 깨진 기록(러너 '$mode')" "$PROJ" "RUNTIME_BINDING_INVALID: $record" bash "$A/scripts/feature-run.sh" --feature a1 $mode
done
via_launcher "B4 깨진 기록" "RUNTIME_BINDING_INVALID: $record" "$WA" a1
jq '.version = 2' "$TMP/runtime.good" > "$record"
every_command "B4 모르는 형식" "RUNTIME_BINDING_INVALID: $record" "$A" "$WA" a1
via_launcher "B4 모르는 형식" "RUNTIME_BINDING_INVALID: $record" "$WA" a1
jq '.runtime_id = "../../elsewhere"' "$TMP/runtime.good" > "$record"; via_launcher "B4 경로 같은 id" "RUNTIME_BINDING_INVALID: $record" "$WA" a1
jq '.manifest_sha256 = "0000"' "$TMP/runtime.good" > "$record"
every_command "B4 다른 manifest" "RUNTIME_VERSION_INVALID: manifest: $A/release-manifest.json" "$A" "$WA" a1
via_launcher "B4 다른 manifest" "RUNTIME_VERSION_INVALID: manifest: $A/release-manifest.json" "$WA" a1
restore
chmod u+w "$A/prompts"; echo x > "$A/prompts/extra.md"
chmod u-w "$A/prompts"
refused "B4 더해진 파일(entry)" "$PROJ" "RUNTIME_VERSION_INVALID: additional: prompts/extra.md" bash "$LAUNCHER" entry --feature a1
refused "B4 더해진 파일(run)" "$PROJ" "RUNTIME_VERSION_INVALID: additional: prompts/extra.md" bash "$LAUNCHER" run --feature a1
refused "B4 더해진 파일(exec)" "$WA" "RUNTIME_VERSION_INVALID: additional: prompts/extra.md" bash "$LAUNCHER" exec feature-recovery.sh project s
chmod u+w "$A/prompts"; mv "$A/prompts/extra.md" "$TMP/extra.md"; chmod u-w "$A/prompts"
chmod u+w "$A" && mv "$A" "$TMP/version-a" || fail "B4: 버전을 옮기지 못함"
via_launcher "B4 없는 버전" "RUNTIME_VERSION_MISSING: 결속된 런타임 $VA 이 설치돼 있지 않다" "$WA" a1
restore_command="$(sed -n "s/.*다시 설치한다: \(.* update [0-9a-f]*\) (.*/\1/p" "$TMP/out")"
[ -n "$restore_command" ] || fail "B4: 되살리는 명령이 안내되지 않음"
eval "manage $restore_command --runtime-dir '$FEATURE_SMOKE_RUNTIME_DIR'" > "$TMP/restore.out" 2>&1 || fail "B4: 안내된 명령이 실패함: $restore_command — $(cat "$TMP/restore.out")"
manage "$LAUNCHER" rollback > /dev/null 2>&1; [ "$(readlink "$STORE/current")" = "versions/$VB" ] || fail "B4: 안내대로 rollback 해도 기본 버전이 돌아오지 않음"
run_in "$PROJ" bash "$LAUNCHER" run --feature a1
[ "$RC" = 3 ] && [ "$(bytes "$WA")" = "$a1_bytes" ] || fail "B4: 되살린 버전으로 이어지지 않음(rc $RC)"
ran "B4(되살린 버전)" "$A"
pass "B4: 다른 버전·사라진·깨진·모르는 형식의 기록, 다른 manifest, 손상·누락된 버전 → 각자의 코드로 쓰기·모델 호출 전에 멈추고, 안내된 update 가 같은 id 를 되살린다"

# ===== S1 =====
WF="$(shared_layout_feature "$PROJ" s1 "$A")" || fail "S1: 준비 실패"
s1_bytes="$(bytes "$WF")"
entry_is() { # label cwd version-dir version-id args… — 세 줄 그대로
  local label="$1" cwd="$2" dir="$3" id="$4"; shift 4
  RC=0; (cd "$cwd" && bash "$LAUNCHER" entry "$@") > "$TMP/entry" 2> "$TMP/out" < /dev/null || RC=$?
  [ "$RC" = 0 ] && [ "$(sed -n 1,3p "$TMP/entry")" = "$(printf 'skill_dir=%s\nlayout=shared\nruntime=%s' "$dir" "$id")" ] || fail "$label: entry 의 출력이 다름(rc $RC): $(cat "$TMP/entry")"
}
entry_is "S1(원본)" "$PROJ" "$A" "$VA" --feature s1; [ "$(wc -l < "$TMP/entry" | tr -d ' ')" = 3 ] || fail "S1: entry 가 세 줄이 아님"
entry_is "S1(worktree 안)" "$WF" "$A" "$VA"
entry_is "S1(다른 피처의 worktree 안에서)" "$(tree_of b2)" "$A" "$VA" --feature s1
entry_is "S1(patch)" "$PROJ" "$A" "$VA" --skill feature-patch --feature s1
[ "$(sed -n 4p "$TMP/entry")" = "document=$A/templates/feature-patch/SKILL.md" ] && [ -f "$A/templates/feature-patch/SKILL.md" ] && [ "$(wc -l < "$TMP/entry" | tr -d ' ')" = 4 ] || fail "S1: patch entry 의 문서 줄이 다름"
entry_is "S1(새 id)" "$PROJ" "$B" "$VB" --feature never-started
entry_is "S1(피처 없이)" "$PROJ" "$B" "$VB" --skill feature-patch
# 피처 없는 명령은 어느 working tree 에서도 설정을 평가하지 않는다 — 설정이 실패해도 기본 버전을 고른다
git -C "$PROJ" worktree add -q --detach "$W/plain-linked" >/dev/null 2>&1 || fail "S1: 피처가 아닌 linked worktree 준비 실패"
[ -f "$W/plain-linked/.claude/feature/config.sh" ] || fail "S1: linked worktree 에 자기 설정 사본이 없음"
cp "$CFG" "$TMP/config.good"; echo 'false' >> "$CFG"; echo 'false' >> "$W/plain-linked/.claude/feature/config.sh"   # 선택은 자기 작업 트리의 설정을 먼저 본다 — 둘 다 실패하게 한다
entry_is "S1(피처 없이, 원본, 설정 실패)" "$PROJ" "$B" "$VB" --skill feature-patch
entry_is "S1(피처 없이, linked worktree, 설정 실패)" "$W/plain-linked" "$B" "$VB" --skill feature-patch
cat "$TMP/config.good" > "$CFG"; cat "$TMP/config.good" > "$W/plain-linked/.claude/feature/config.sh"
on_a() { # label cwd want-rc cmd… — A 만 돌고 결속은 그대로
  local label="$1" cwd="$2" want="$3"; shift 3
  run_in "$cwd" "$@"
  [ "$RC" = "$want" ] || fail "S1($label): 종료 코드 $RC (기대 $want)"
  ran "S1($label)" "$A"
  [ ! -d "$WF" ] || [ "$(bytes "$WF")" = "$s1_bytes" ] || fail "S1($label): 결속이 바뀜"
}
on_a "run" "$PROJ" 3 bash "$LAUNCHER" run --feature s1
grep '\[SKILL REFERENCE\]' "$TMP/out" | grep -q "$A/references/" && ! grep -q "$B/" "$TMP/out" || fail "S1: 안내된 참조 문서가 A 의 것이 아님"
on_a "물리 경로" "$PROJ" 3 bash "$A/scripts/feature-run.sh" --feature s1
on_a "worktree 안의 run" "$WF" 3 bash "$LAUNCHER" run
on_a "--worktree 로 지정한 run" "$PROJ" 3 bash "$LAUNCHER" run --worktree "$WF"
on_a "명시 루트의 run" / 3 env FEATURE_PROJECT_ROOT="$PROJ" bash "$LAUNCHER" run --feature s1
on_a "비용 조회" "$PROJ" 0 bash "$LAUNCHER" run --feature s1 --cost-report
on_a "worktree 안의 exec" "$WF" 0 bash "$LAUNCHER" exec codex-app-server.sh status
# 피처를 --feature 가 아니라 경로로 가리키는 명령
on_a "경로로 가리킨 사용량 수집" "$PROJ" 0 bash "$LAUNCHER" exec parent-usage.sh collect "$WF"
on_a "경로로 가리킨 러너 감시" "$PROJ" 3 bash "$LAUNCHER" exec runner-watch.sh "$WF" --startup-sec 1 --interval 1
mkdir -p "$WF/.agent-work/native-agent"; on_a "--dir 로 가리킨 이어가기 조회" "$PROJ" 0 bash "$LAUNCHER" exec native-continuation.sh status --dir "$WF/.agent-work/native-agent"
contract_fixture_design "$WF" s1 || fail "S1: 설계 초안 준비 실패"
config_fixture_set "$CFG" FEATURE_MAX_COST_USD 0   # 예산 0 이면 합의 루프가 검증자를 부르기 직전에 멈춘다(모델 0회)
on_a "하위 루프" "$PROJ" 2 bash "$LAUNCHER" run --feature s1
grep -q "|$A/scripts/consensus-loop.sh" "$MARKS" || fail "S1: 하위 루프가 돌지 않음"
cp "$WF/.agent-work/contract-state.json" "$TMP/contract-state.json"
on_a "이어서 실행" "$PROJ" 2 bash "$LAUNCHER" run --feature s1
[ "$(jq -S .canonical_sha256 "$WF/.agent-work/contract-state.json")" = "$(jq -S .canonical_sha256 "$TMP/contract-state.json")" ] || fail "S1: 이어서 실행이 수용을 되풀이함"
config_fixture_set "$CFG" FEATURE_MAX_COST_USD ""
echo "피처의 변경" > "$WF/new.txt"
on_a "finalize 전 patch" "$PROJ" 0 bash "$LAUNCHER" exec feature-patch.sh --feature s1
mark_done "$WF" "$A"
on_a "reapprove" "$PROJ" 0 bash "$LAUNCHER" run --feature s1 --reapprove
grep -q '승인 지문 유효' "$TMP/out" || fail "S1: reapprove 가 승인 지문을 확인하지 않음"
on_a "finalize" "$PROJ" 0 bash "$LAUNCHER" run --feature s1 --finalize
[ ! -e "$WF" ] && [ "$(cat "$PROJ/new.txt")" = "피처의 변경" ] && ! git -C "$PROJ" status --porcelain | grep -q 'agent-work' || fail "S1: finalize 가 반영·정리를 끝내지 않음"
ARCHIVE="$(ls -d "$PROJ/.agent-work/archive/worktree/s1"/*)"
for file in manifest.json finalize.json; do
  [ "$(jq -cS .runtime "$ARCHIVE/$file")" = "$(jq -cS . "$ARCHIVE/agent-work/runtime.json")" ] && [ "$(jq -r .runtime.runtime_id "$ARCHIVE/$file")" = "$VA" ] || fail "S1: archive 의 $file 에 결속이 없음"
done
on_a "finalize 재시도" "$PROJ" 0 bash "$LAUNCHER" run --feature s1 --finalize; grep -q 'already finalized' "$TMP/out" || fail "S1: 재시도가 already finalized 가 아님"
on_a "finalize 진단" "$PROJ" 0 bash "$LAUNCHER" run --feature s1 --finalize-diagnose
on_a "finalize 뒤 비용 조회" "$PROJ" 0 bash "$LAUNCHER" run --feature s1 --cost-report
on_a "다른 피처의 worktree 에서 finalize 뒤 비용 조회" "$(tree_of b2)" 0 bash "$LAUNCHER" run --feature s1 --cost-report
on_a "archive 지정 진단" "$PROJ" 0 bash "$LAUNCHER" run --feature s1 --finalize-diagnose --archive-dir "$ARCHIVE"
on_a "finalize 뒤 patch" "$PROJ" 0 bash "$LAUNCHER" exec feature-patch.sh --feature s1 --summary --feature
entry_is "S1(finalize 뒤 patch entry)" "$PROJ" "$A" "$VA" --skill feature-patch --feature s1
# 연결된 원본의 피처도 main·그 원본·제3의 worktree 에서 같은 기록과 결속 버전을 쓴다
LO="$W/linked-origin"; git -C "$PROJ" worktree add -q --detach "$LO" >/dev/null 2>&1 || fail "S1: 연결된 원본 준비 실패"
run_in "$LO" bash "$A/scripts/feature-run.sh" --feature lo; WL="$(tree_of lo)"; [ "$RC" = 3 ] && bound_to "$WL" "$VA" || fail "S1: 연결된 원본의 피처 준비 실패(rc $RC)"
echo "연결된 원본의 변경" > "$WL/lo.txt"
entry_is "S1(연결된 원본, finalize 전 patch entry)" "$PROJ" "$A" "$VA" --skill feature-patch --feature lo
on_a "연결된 원본, finalize 전 patch" "$PROJ" 0 bash "$LAUNCHER" exec feature-patch.sh --feature lo
LP="$LO/.agent-work/feature-patch/lo"; [ "$(jq -r .origin_root "$LP/meta.json")" = "$LO" ] || fail "S1: finalize 전 patch 의 원본이 다름"
mark_done "$WL" "$A"; on_a "연결된 원본의 finalize" "$LO" 0 bash "$LAUNCHER" run --feature lo --finalize
LA="$(ls -d "$LO/.agent-work/archive/worktree/lo"/*)"
trees_state() { local tree; for tree in "$PROJ" "$LO" "$W/plain-linked"; do GIT_OPTIONAL_LOCKS=0 git -C "$tree" status --porcelain; shasum "$(git -C "$tree" rev-parse --absolute-git-dir)/index"; done; }
trees_before="$(trees_state)"
patch_same() { # label cwd archive — entry·exec·직접 실행이 같은 기록과 A 를 쓴다
  local way
  entry_is "S1($1, patch entry)" "$2" "$A" "$VA" --skill feature-patch --feature lo
  for way in "$LAUNCHER exec feature-patch.sh" "$A/scripts/feature-patch.sh"; do
    echo stale > "$LP/patch.txt"
    # shellcheck disable=SC2086
    on_a "$1, $way" "$2" 0 bash $way --feature lo
    cmp -s "$3/feature.patch" "$LP/patch.txt" && jq -e --arg root "$LO" --arg origin "finalize archive $(basename "$3") (FINALIZED)" --slurpfile rec "$3/finalize.json" \
      '.origin_root == $root and .origin == $origin and .base_tree == $rec[0].base_tree and .feature_tree == $rec[0].feature_tree' "$LP/meta.json" >/dev/null || fail "S1($1, $way): 연결된 원본의 기록과 다름"
  done
}
for cwd in "$PROJ" "$LO" "$W/plain-linked"; do patch_same "$cwd" "$cwd" "$LA"; done
on_a "명시 루트의 patch" / 0 env FEATURE_PROJECT_ROOT="$PROJ" bash "$LAUNCHER" exec feature-patch.sh --feature lo
# 더 최근의 손상된 기록은 건너뛰고, 유효한 기록이 없으면 기본 버전으로 대신하지 않는다
BAD="$LO/.agent-work/archive/worktree/lo/99990101-000000"; cp -R "$LA" "$BAD"; jq '.runtime.created_at = "다름"' "$LA/finalize.json" > "$BAD/finalize.json"
patch_same "더 최근의 손상된 기록" "$PROJ" "$LA"
cp "$LA/finalize.json" "$TMP/lo.good"; echo '{' > "$LA/finalize.json"
for way in "$LAUNCHER entry --skill feature-patch" "$LAUNCHER exec feature-patch.sh" "$A/scripts/feature-patch.sh"; do
  # shellcheck disable=SC2086
  refused "S1(유효한 기록 없음: $way)" "$PROJ" "feature lo 의 유효한 finalize 기록이 원본 $LO 에 없다" bash $way --feature lo
  grep -qF "$BAD: RUNTIME_BINDING_INVALID" "$TMP/out" && grep -qF "$LA: finalize.json" "$TMP/out" || fail "S1: 기록마다의 원인이 없음: $(cat "$TMP/out")"
done
cat "$TMP/lo.good" > "$LA/finalize.json"; mv "$BAD" "$TMP/lo-bad"
# 같은 id 의 기록이 두 원본에 있으면 제3의 worktree 에서는 멈춘다
TWIN="$PROJ/.agent-work/archive/worktree/lo/20260101-000000"; mkdir -p "$TWIN"; cp "$LA/feature.patch" "$TWIN/"; jq --arg root "$PROJ" 'del(.runtime) | .source_root = $root' "$LA/finalize.json" > "$TWIN/finalize.json"
for way in "$LAUNCHER entry --skill feature-patch" "$LAUNCHER exec feature-patch.sh" "$A/scripts/feature-patch.sh"; do
  # shellcheck disable=SC2086
  refused "S1(두 원본의 같은 id: $way)" "$W/plain-linked" "feature lo 의 finalize 기록이 여러 원본에 있어" bash $way --feature lo
done
patch_same "두 원본의 같은 id, 연결된 원본" "$LO" "$LA"
entry_is "S1(두 원본의 같은 id, main 의 결속 없는 기록)" "$PROJ" "$B" "$VB" --skill feature-patch --feature lo
[ "$(trees_state)" = "$trees_before" ] || fail "S1: patch 가 어느 working tree 의 status 나 index 를 바꿈"
for args in "feature-run.sh --feature s1 --finalize" "feature-run.sh --feature s1 --finalize-diagnose" "feature-patch.sh --feature s1"; do
  # shellcheck disable=SC2086
  refused "S1(다른 버전으로 archive 읽기: $args)" "$PROJ" "RUNTIME_BINDING_MISMATCH: .*$ARCHIVE" bash "$B/scripts/"$args
done
jq '.runtime.origin_root = "/elsewhere"' "$ARCHIVE/finalize.json" > "$TMP/finalize.json"; cp "$ARCHIVE/finalize.json" "$TMP/finalize.good"; cat "$TMP/finalize.json" > "$ARCHIVE/finalize.json"
refused "S1(사본끼리 다른 archive)" "$PROJ" "RUNTIME_BINDING_INVALID: $ARCHIVE/" bash "$LAUNCHER" run --feature s1 --finalize
cat "$TMP/finalize.good" > "$ARCHIVE/finalize.json"
entry_is "S1(정리된 id 의 새 시작)" "$PROJ" "$B" "$VB" --feature s1
default_to "$VA"; entry_is "S1(rollback 뒤 새 id)" "$PROJ" "$A" "$VA" --feature never-started; entry_is "S1(rollback 뒤 B 피처)" "$PROJ" "$B" "$VB" --feature b2
run_in "$PROJ" bash "$LAUNCHER" run --feature b2; [ "$RC" = 3 ] && bound_to "$(tree_of b2)" "$VB" || fail "S1: rollback 뒤 B 피처가 이어지지 않음(rc $RC)"; ran "S1(rollback 뒤 B 피처)" "$B"
default_to "$VB"
pass "S1: B 가 기본이어도 A 피처의 모든 진입·조회·반영은 A 로 돌고, archive 가 결속을 보존하며, 새 id 는 기본 버전을 쓴다"

# ===== W1 =====
STATE="$W/state"; shared_layout_project "$STATE" "$A" && config_fixture_set "$STATE/.claude/feature/config.sh" WORK_DIR .state && echo ".state/" >> "$STATE/.gitignore" || fail "W1: 프로젝트 준비 실패"
CUSTOM="$W/custom-tree"; PLAIN="$W/state-feature-w2"
run_in "$STATE" bash "$A/scripts/feature-run.sh" --feature w1 --branch topic/w1 --worktree "$CUSTOM"; [ "$RC" = 3 ] && bound_to "$CUSTOM" "$VA" && [ -f "$CUSTOM/.state/feature.json" ] || fail "W1: 지정한 경로의 피처 준비 실패(rc $RC)"
run_in "$STATE" bash "$A/scripts/feature-run.sh" --feature w2; [ "$RC" = 3 ] && bound_to "$PLAIN" "$VA" && [ -f "$PLAIN/.state/run-state.json" ] || fail "W1: 관례 경로의 피처 준비 실패(rc $RC)"
entry_is "W1(지정한 경로의 worktree 안)" "$CUSTOM" "$A" "$VA" --feature w1
entry_is "W1(지정한 경로의 worktree 안, 피처 없이)" "$CUSTOM" "$A" "$VA"
entry_is "W1(원본)" "$STATE" "$A" "$VA" --feature w2
entry_is "W1(worktree 안)" "$PLAIN" "$A" "$VA" --feature w2
mv "$CUSTOM/.agent-work/runtime.json" "$TMP/w1.json"; mv "$PLAIN/.agent-work/runtime.json" "$TMP/w2.json"
refused "W1(지정한 경로, 사라진 기록)" "$CUSTOM" "RUNTIME_BINDING_MISSING: $CUSTOM/" bash "$LAUNCHER" entry --feature w1
refused "W1(worktree 안, 사라진 기록)" "$PLAIN" "RUNTIME_BINDING_MISSING: $PLAIN/" bash "$LAUNCHER" entry --feature w2
refused "W1(원본, 사라진 기록)" "$STATE" "RUNTIME_BINDING_MISSING: $PLAIN/" bash "$LAUNCHER" entry --feature w2
refused "W1(사라진 기록의 exec)" "$STATE" "RUNTIME_BINDING_MISSING: $CUSTOM/" bash "$LAUNCHER" exec runner-watch.sh "$CUSTOM"
# 피처를 지정하지 않으면 설정을 평가하지 않고 기본 버전을 고른다 — 그 러너가 원본 기록을 대조해 쓰기 전에 멈춘다
refused "W1(사라진 기록의 피처 없는 run)" "$PLAIN" "PROJECT_PATH_INVALID: $PLAIN/.state/feature.json 에 기록된 원본" bash "$LAUNCHER" run
pass "W1: 바뀐 WORK_DIR 과 지정한 worktree 경로가 겹쳐도 결속된 버전을 고르고, 기록만 사라진 피처는 기본 버전으로 대신하지 않는다"

# ===== S2 =====
# 결속 없는 archive(프로젝트 사본 시절의 기록)
OLD="$PROJ/.agent-work/archive/worktree/old/20250101-000000"; mkdir -p "$OLD"
echo "old patch" > "$OLD/feature.patch"; jq 'del(.runtime)' "$ARCHIVE/finalize.json" > "$OLD/finalize.json"
run_in "$PROJ" bash "$LAUNCHER" run --feature old --finalize-diagnose
[ "$RC" = 0 ] && grep -q '런타임 결속이 없다(프로젝트 사본이 만든 기록)' "$TMP/out" || fail "S2: 결속 없는 archive 를 알리고 읽지 않음(rc $RC)"
ran "S2(결속 없는 archive)" "$B"
# WORK_DIR 을 바꾼 프로젝트의 archive
git init -q "$W/custom"; mkdir -p "$W/custom/.claude/feature" "$W/custom/.state/archive/worktree/done/20260101-000000"
{ cat "$CFG"; echo 'WORK_DIR=".state"'; } > "$W/custom/.claude/feature/config.sh"
echo "done patch" > "$W/custom/.state/archive/worktree/done/20260101-000000/feature.patch"
jq --arg root "$W/custom" '.feature = "done" | .source_root = $root | .runtime.origin_root = $root' "$ARCHIVE/finalize.json" > "$W/custom/.state/archive/worktree/done/20260101-000000/finalize.json"
entry_is "S2(설정된 WORK_DIR 의 archive)" "$W/custom" "$A" "$VA" --skill feature-patch --feature done
# 프로젝트 사본·초기화 안 된 저장소
EMB="$W/embedded"; git init -q -b main "$EMB"; mkdir -p "$EMB/.claude/skills" "$EMB/.claude/hooks"
printf '# 스모크 프로젝트 규칙\n' > "$EMB/.claude/hooks/core_rules.md" || fail "S2: 프로젝트 사본 규칙 준비 실패"
cp -R "$PROJECT_SRC/.claude/skills/feature" "$EMB/.claude/skills/feature" && config_fixture_reset "$EMB/.claude/skills/feature/config.sh" && config_fixture_set "$EMB/.claude/skills/feature/config.sh" TEST_CMD CHANGE_ME LINT_CMD CHANGE_ME && cp -R "$PROJECT_SRC/.claude/skills/feature-patch" "$EMB/.claude/skills/feature-patch" || fail "S2: 프로젝트 사본 준비 실패"
RC=0; (cd "$EMB" && bash "$LAUNCHER" entry --skill feature-patch --feature x) > "$TMP/entry" 2> "$TMP/out" || RC=$?
[ "$RC" = 0 ] && [ "$(cat "$TMP/entry")" = "$(printf 'skill_dir=%s\nlayout=embedded\nruntime=embedded\ndocument=%s' "$EMB/.claude/skills/feature" "$EMB/.claude/skills/feature-patch/SKILL.md")" ] || fail "S2: 프로젝트 사본의 entry 가 다름(rc $RC): $(cat "$TMP/entry")"
run_in "$EMB" bash "$LAUNCHER" run --no-such-option
[ "$RC" = 1 ] && grep -q 'CHANGE_ME' "$TMP/out" || fail "S2: run 이 프로젝트 사본의 러너를 실행하지 않음(rc $RC)"
# 결속된 피처를 프로젝트 사본이 연다
COPY="$TMP/embedded-copy/.claude"; mkdir -p "$COPY/skills" "$COPY/hooks"; echo rules > "$COPY/hooks/core_rules.md"
cp -R "$PROJECT_SRC/.claude/skills/feature" "$COPY/skills/feature" && cat "$CFG" > "$COPY/skills/feature/config.sh" || fail "S2: 프로젝트 사본 준비 실패"
refused "S2(프로젝트 사본이 연 결속 피처)" "$PROJ" "RUNTIME_BINDING_MISMATCH: 이 피처는 런타임 $VA 에" bash "$COPY/skills/feature/scripts/feature-run.sh" --feature a1
git init -q "$W/bare"
refused "S2(초기화 안 된 저장소)" "$W/bare" "PROJECT_PATH_INVALID: 프로젝트 설정이 없다: $W/bare/.claude/feature/config.sh .*feature-skill init" bash "$LAUNCHER" entry --feature x
refused "S2(저장소 밖)" "$W" "PROJECT_PATH_INVALID: 현재 디렉터리\($W\)" bash "$LAUNCHER" run --feature x
refused "S2(다른 저장소의 worktree)" "$PROJ" "PROJECT_PATH_INVALID: 작업 트리\($EMB\)" bash "$LAUNCHER" run --worktree "$EMB"
refused "S2(루트가 아닌 명시 루트)" "$PROJ" "PROJECT_PATH_INVALID: FEATURE_PROJECT_ROOT" env FEATURE_PROJECT_ROOT="$PROJ/.claude" bash "$LAUNCHER" entry
for name in "" feature-worktree.sh ../feature-run.sh lib/release.sh feature-skill.sh none.sh; do refused "S2(exec '$name')" "$PROJ" "exec: 단독으로 실행하는 스크립트가 아니다" bash "$LAUNCHER" exec "$name"; done
# 인자·표준 입력·종료 코드는 그대로 전달된다
jq -nc '{status:"DONE", exit_code:0, worktree:"/w w"}' > "$TMP/result.json"
want="$(bash "$B/scripts/native-envelope.sh" result /dev/stdin < "$TMP/result.json")"; got="$(cd "$PROJ" && bash "$LAUNCHER" exec native-envelope.sh result /dev/stdin < "$TMP/result.json")"
[ -n "$want" ] && [ "$got" = "$want" ] || fail "S2: exec 가 인자·표준 입력을 그대로 넘기지 않음: $got"
run_in "$PROJ" bash "$LAUNCHER" exec native-envelope.sh; direct=0; bash "$B/scripts/native-envelope.sh" > /dev/null 2>&1 || direct=$?
[ "$RC" = "$direct" ] && [ "$RC" != 0 ] || fail "S2: exec 의 종료 코드가 다름($RC / $direct)"
pass "S2: 결속 없는 archive·바뀐 WORK_DIR·프로젝트 사본·초기화 안 된 저장소·저장소 밖·다른 저장소·exec 이름, 인자·입력·종료 코드 전달"

# ===== S3 =====
config_fixture_set "$CFG" CLAUDE_BACKEND native; config_fixture_set "$CFG" VALIDATOR_CLI claude; config_fixture_set "$CFG" VALIDATOR_MODEL claude-opus-5-5; config_fixture_set "$CFG" FEATURE_MAX_COST_USD ""
run_in "$PROJ" bash "$A/scripts/native-agent-bridge.sh" prepare-agents; [ "$RC" = 0 ] || fail "S3: agent 정의 준비 실패(rc $RC)"
WN="$(shared_layout_feature "$PROJ" s3 "$A")" && contract_fixture_design "$WN" s3 || fail "S3: 준비 실패"
native_run() { run_in "$PROJ" env CLAUDE_CODE_SESSION_ID=sess-main FEATURE_CONTINUATION_POLL_SEC=0.2 bash "$LAUNCHER" run --feature s3; }
native_run
[ "$RC" = 42 ] || fail "S3: native 검증자 요청으로 멈추지 않음(rc $RC)"
ran "S3(요청 발행)" "$A"
request="$(jq -r .request_path "$WN/.agent-work/native-agent/pending.json")"; rid="$(jq -r .request_id "$request")"; continuation="$WN/.agent-work/native-agent/continuation/$rid.json"
[ "$(jq -r .runtime_id "$request")" = "$VA" ] && [ "$(jq -r .runtime_id "$continuation")" = "$VA" ] && [ "$(jq -r .runner "$continuation")" = "$A/scripts/feature-run.sh" ] || fail "S3: 요청·이어가기 기록의 버전이나 러너 경로가 A 가 아님"
recovery="$(cd "$PROJ" && bash "$A/scripts/feature-recovery.sh" project sess-main --project-dir "$PROJ")"
[ "$(jq -r '.[0].runner_command' <<< "$recovery")" = "cd $PROJ && bash $A/scripts/feature-run.sh '--feature' 's3'" ] || fail "S3: 복구가 준 명령이 기록된 A 의 러너가 아님: $recovery"
# 다른 버전의 이어가기 명령은 이 기록을 쓰지 않는다(감시자가 갱신하는 기록 자체는 heartbeat 가 바뀐다)
foreign() { # 하위 명령과 인자…
  RC=0; (cd "$PROJ" && MARKS= bash "$B/scripts/native-continuation.sh" "$@") > "$TMP/out" 2>&1 < /dev/null || RC=$?
  [ "$RC" = 1 ] && grep -q "^\[FAIL\] RUNTIME_BINDING_MISMATCH: .*$VA" "$TMP/out" && [ "$(ls "${continuation%/*}" | grep -v "\.tmp\.")" = "$listed" ] && [ "$(jq -r .generation "$continuation")" = "$generation" ] || fail "S3: 다른 버전의 이어가기 $1 이 거부되지 않았거나 기록을 바꿈(rc $RC)"
}
listed="$(ls "${continuation%/*}" | grep -v "\.tmp\.")";   # 살아 있는 감시자의 heartbeat 원자 쓰기 임시 파일(<id>.json.tmp.<pid>)은 비교에서 뺀다
 generation="$(jq -r .generation "$continuation")"
foreign status --dir "$WN/.agent-work/native-agent"; foreign cancel --dir "$WN/.agent-work/native-agent" "$rid"
foreign start --dir "$WN/.agent-work/native-agent" --request "$request" --launch-root "$PROJ" --runner "$B/scripts/feature-run.sh" --origin "$PROJ" --runtime-id "$VB"
MARKS= bash "$A/scripts/native-continuation.sh" cancel --dir "$WN/.agent-work/native-agent" "$rid" > /dev/null 2>&1
n=0; while [ "$(jq -r .phase "$continuation")" = WAIT_NATIVE ] && [ "$n" -lt 100 ]; do sleep 0.1; n=$((n + 1)); done
# 후속 대기는 훅 이벤트와 같은 고르기·검증을 거친다 — 다른 버전의 훅으로 시작해도 기록의 요청이 결속된 버전이 기다리고, 다른 버전의 기록이나 손상된 버전은 기다리지 않는다
mkdir -p "$TMP/s3wait"; cp "$continuation" "$TMP/s3wait/ok.json"; jq --arg v "$VB" '.runtime_id = $v' "$continuation" > "$TMP/s3wait/forged.json"; cp "$continuation" "$TMP/s3wait/broken.json"
s3_wait() { # label 기록 rc 문구 — B 의 훅으로 후속 대기를 시작한다
  RC=0; (cd "$PROJ" && CLAUDE_CODE_SESSION_ID=sess-main FEATURE_DELIVERY_MODE=legacy bash "$B/hooks/feature_native_wake.sh" --wait "$2" "$(jq -r .generation "$2")") > "$TMP/out" 2>&1 < /dev/null || RC=$?
  [ "$RC" = "$3" ] && grep -q -- "$4" "$TMP/out" || fail "S3($1): 후속 대기의 결과가 다름(rc $RC): $(cat "$TMP/out")"
}
s3_wait "결속 버전의 후속 대기" "$TMP/s3wait/ok.json" 0 "^\[FEATURE-CONTINUATION\] request $rid → "
[ -f "$TMP/s3wait/ok.wake.json" ] || fail "S3: 결속 버전의 후속 대기가 전달을 기록하지 않음"
s3_wait "다른 버전의 기록" "$TMP/s3wait/forged.json" 1 "RUNTIME_BINDING_MISMATCH: 감시 기록 .* 는 런타임 '$VB' 의 것이다"
budget="$A/scripts/native-wake-budget.sh"; cp -p "$budget" "$TMP/s3wait/budget.saved"; chmod u+w "$budget"; echo '# 변조' >> "$budget"
s3_wait "손상된 결속 버전" "$TMP/s3wait/broken.json" 1 "RUNTIME_VERSION_INVALID"
mode="$(file_mode "$TMP/s3wait/budget.saved")" &&
  cat "$TMP/s3wait/budget.saved" > "$budget" && chmod "$mode" "$budget" || fail "S3: budget mode 복구 실패"
# 기록의 러너 경로가 다른 버전을 가리켜도 보조 스크립트는 검증한 버전의 것만 읽는다
jq --arg r "$B/scripts/feature-run.sh" '.runner = $r' "$continuation" > "$TMP/s3wait/runner.json"
budget_b="$B/scripts/native-wake-budget.sh"; cp -p "$budget_b" "$TMP/s3wait/budget-b.saved"; chmod u+w "$budget_b"; echo "touch '$TMP/s3wait/b-helper-ran'" >> "$budget_b"
s3_wait "기록의 러너가 다른 버전" "$TMP/s3wait/runner.json" 0 "^\[FEATURE-CONTINUATION\] request $rid → "
mode="$(file_mode "$TMP/s3wait/budget-b.saved")" &&
  cat "$TMP/s3wait/budget-b.saved" > "$budget_b" && chmod "$mode" "$budget_b" || fail "S3: budget_b mode 복구 실패"
[ ! -e "$TMP/s3wait/b-helper-ran" ] || fail "S3: 후속 대기가 기록의 러너 경로에서 다른 버전의 예산 헬퍼를 실행함"
# manifest 가 없어진 버전의 훅을 직접 실행해도 프로젝트 사본으로 보지 않는다 — 관리 명령이 그 버전을 거부한다
cp "$continuation" "$TMP/s3wait/no-manifest.json"; mode_a="$(file_mode "$A")" || fail "S3: A mode 읽기 실패"; chmod u+w "$A"
mv "$A/release-manifest.json" "$TMP/s3wait/manifest.saved" || fail "S3: manifest 를 옮기지 못함"
RC=0; (cd "$PROJ" && CLAUDE_CODE_SESSION_ID=sess-main FEATURE_DELIVERY_MODE=legacy bash "$A/hooks/feature_native_wake.sh" --wait "$TMP/s3wait/no-manifest.json" "$(jq -r .generation "$continuation")") > "$TMP/out" 2>&1 < /dev/null || RC=$?
mv "$TMP/s3wait/manifest.saved" "$A/release-manifest.json"; chmod "$mode_a" "$A"
[ "$RC" = 1 ] && grep -q "RUNTIME_VERSION_INVALID" "$TMP/out" || fail "S3(manifest 없는 버전의 직접 후속 대기): 거부하지 않음(rc $RC): $(cat "$TMP/out")"
[ ! -e "$TMP/s3wait/forged.wake.json" ] && [ ! -e "$TMP/s3wait/broken.wake.json" ] && [ ! -e "$TMP/s3wait/no-manifest.wake.json" ] || fail "S3: 거부한 후속 대기가 전달을 기록함"
before="$(shasum -a 256 < "$request")"
: > "$MARKS"; RC=0; (export CLAUDE_CODE_SESSION_ID=sess-main FEATURE_NATIVE_CONTINUATION=manual; eval "$(jq -r '.[0].runner_command' <<< "$recovery")") > "$TMP/out" 2>&1 < /dev/null || RC=$?
[ "$RC" = 42 ] && [ "$(shasum -a 256 < "$request")" = "$before" ] && [ "$(jq -r .request_path "$WN/.agent-work/native-agent/pending.json")" = "$request" ] || fail "S3: 안내된 명령이 같은 요청을 그대로 다시 제시하지 않음(rc $RC)"
ran "S3(안내된 명령)" "$A"
mv "$continuation" "$TMP/continuation.json"
[ "$(cd "$PROJ" && bash "$A/scripts/feature-recovery.sh" project sess-main --project-dir "$PROJ" | jq -r '.[0].runner_command')" = "cd $PROJ && bash $A/scripts/feature-run.sh --feature s3" ] || fail "S3: 이어가기 기록이 없을 때의 복구 명령이 A 의 물리 경로가 아님"
# 결속이 JSON 으로만 읽히고 형식·manifest 가 맞지 않으면 감시 기록도 원본 색인도 쓰지 않는다 — 시작한 위치(--launch-root)는 판정에 들지 않는다
bind="$WN/.agent-work/runtime.json"; cp "$bind" "$TMP/s3.bind"; index="$PROJ/.agent-work/native-continuations/$rid.path"; index_before="$(cat "$index" 2>/dev/null)"
s3_start() { # label code — A 의 감시 시작이 코드와 함께 거부되고 아무것도 쓰지 않는다
  RC=0; MARKS= bash "$A/scripts/native-continuation.sh" start --dir "$WN/.agent-work/native-agent" --request "$request" --launch-root "$PROJ" --runner "$A/scripts/feature-run.sh" \
    --origin "$PROJ" --runtime-id "$VA" > "$TMP/out" 2>&1 < /dev/null || RC=$?
  [ "$RC" = 1 ] && grep -qE "^\[FAIL\] $2" "$TMP/out" && [ ! -e "$continuation" ] && [ "$(cat "$index" 2>/dev/null)" = "$index_before" ] || fail "S3($1): 온전하지 않은 결속인데 감시를 시작했거나 쓰기가 있음(rc $RC): $(cat "$TMP/out")"
}
jq -n --arg id "$VA" '{runtime_id: $id}' > "$bind"; s3_start "필드가 모자란 결속" "RUNTIME_BINDING_INVALID"
jq '.manifest_sha256 = "0000"' "$TMP/s3.bind" > "$bind"; s3_start "다른 manifest" "RUNTIME_VERSION_INVALID: manifest"
mv "$bind" "$TMP/s3.bind.moved"; s3_start "사라진 결속" "RUNTIME_BINDING_MISSING"
cp "$TMP/s3.bind" "$bind"
# 요청의 worktree_root 가 실제 git 작업 트리가 아니거나 origin_root 와 같은 저장소가 아니면, 결속 사본이 있어도 거부한다
request_orig="$request"
s3_forged() { # label jq-args… filter — 변조한 요청 사본으로 시작하면 PROJECT_PATH_INVALID 로 거부되고 아무것도 쓰지 않는다
  local label="$1"; shift
  request="$TMP/s3.forged.json"; jq "$@" "$request_orig" > "$request"
  s3_start "$label" "PROJECT_PATH_INVALID"; request="$request_orig"
}
fake="$TMP/s3.fake"; mkdir -p "$fake/.agent-work"; echo "gitdir: /nonexistent" > "$fake/.git"; cp "$bind" "$fake/.agent-work/runtime.json"
s3_forged "git 이 아닌 디렉터리에 .git 파일과 결속 사본" --arg w "$fake" '.worktree_root = $w'
other="$TMP/s3.other"; mkdir -p "$other" && git -C "$other" init -q
s3_forged "다른 저장소의 origin_root" --arg o "$other" '.origin_root = $o'
s3_forged "origin_root 없음" 'del(.origin_root)'
mkdir -p "$other/.agent-work" && cp "$bind" "$other/.agent-work/runtime.json"
s3_forged "다른 저장소로 worktree_root·origin_root 를 함께 바꾸고 결속을 복사" --arg o "$other" '.worktree_root = $o | .origin_root = $o'
pass "S3: native 요청·이어가기 기록은 결속 버전과 그 러너의 경로를 담고, 복구 명령은 같은 요청을 A 로 이어 가며, 후속 대기는 결속 버전을 검증한 뒤에만 기다린다"

# ===== L1 =====
grep -qF "'$A/scripts/feature-live' --root '$WN' --lock-held" "$SHARED_LAYOUT_VIEWER_LOG" || grep -qF "$A/scripts/feature-live --root $WN --lock-held" "$SHARED_LAYOUT_VIEWER_LOG" || fail "L1: 러너가 결속 버전의 뷰어를 피처 worktree 로 열지 않음: $(tail -2 "$SHARED_LAYOUT_VIEWER_LOG")"
store_before="$(digest "$A")"
"$A/scripts/feature-live" --root "$WN" > "$TMP/viewer.out" 2>&1 & viewer=$!
n=0; while [ ! -f "$WN/.agent-work/.feature-live.lock/viewer.pid" ] && [ "$n" -lt 50 ]; do sleep 0.1; n=$((n + 1)); done
[ "$(cat "$WN/.agent-work/.feature-live.lock/viewer.pid" 2>/dev/null)" = "$viewer" ] || fail "L1: 뷰어의 잠금이 피처 worktree 에 없음: $(cat "$TMP/viewer.out")"
kill "$viewer"; wait "$viewer" 2>/dev/null
[ ! -e "$WN/.agent-work/.feature-live.lock" ] && [ "$(digest "$A")" = "$store_before" ] || fail "L1: 잠금이 남았거나 버전 디렉터리가 바뀜"
"$A/scripts/feature-live" --root "$W/none" > "$TMP/out" 2>&1 && fail "L1: 없는 --root 를 받아들임"
pass "L1: 뷰어는 결속 버전의 것이고 로그·잠금은 --root 아래다"

# ===== B5 =====
config_fixture_set "$CFG" CLAUDE_BACKEND legacy_cli
for round in 1 2 3; do
  pids=""
  for ref in A B A; do (MARKS= shared_layout_manage "$LAUNCHER" update "$ref") > "$TMP/b5-update-$ref.log" 2>&1 < /dev/null & pids="$pids $!"; done
  for i in 1 2 3 4; do
    (cd "$PROJ" && MARKS="$TMP/b5-marks-$round-$i" FEATURE_BOOTSTRAP_DEBUG_HOOK="sleep 0.$i" bash "$LAUNCHER" run --feature "b5-$round-$i") > "$TMP/b5-$round-$i.log" 2>&1 < /dev/null & pids="$pids $!"
  done
  failed=0; for pid in $pids; do wait "$pid" || { rc=$?; [ "$rc" = 3 ] || failed="$rc"; }; done
  [ "$failed" = 0 ] || fail "B5($round): 동시 update·시작 가운데 하나가 $failed 로 끝남: $(tail -n 3 "$TMP"/b5-update-*.log "$TMP"/b5-"$round"-*.log)"
  for i in 1 2 3 4; do
    tree="$(tree_of "b5-$round-$i")"; id="$(jq -r .runtime_id "$tree/.agent-work/runtime.json")"
    case "$id" in "$VA"|"$VB") ;; *) fail "B5($round-$i): 결속이 없거나 모르는 버전: $id" ;; esac
    cp "$TMP/b5-marks-$round-$i" "$MARKS"; ran "B5($round-$i)" "$STORE/versions/$id"
    run_in "$PROJ" bash "$LAUNCHER" run --feature "b5-$round-$i"; [ "$RC" = 3 ] || fail "B5($round-$i): 결속된 버전으로 이어지지 않음(rc $RC)"; ran "B5($round-$i 재실행)" "$STORE/versions/$id"
  done
done
pass "B5: 동시 update 와 동시 시작에서 모든 피처가 완전한 한 버전에 결속되고 그 버전만 돌았다"

[ ! -s "$CALLS" ] || fail "모델 CLI 가 불렸다: $(cat "$CALLS")"
echo "smoke-feature-binding: 모두 통과"
