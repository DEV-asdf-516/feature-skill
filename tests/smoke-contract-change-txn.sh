#!/usr/bin/env bash
# =============================================================
# tests/smoke-contract-change-txn.sh — 계약 변경 트랜잭션(보관·복원·적용 완료·되돌림)의 완료 불변조건 실패 주입 행렬.
#   러너 없이 모듈만 불러 함수 단위로 돈다(모델·네트워크·검사 명령 0회). 통합 경로(러너 G0·미리 보기·안내)는 smoke-contract-change.sh 가 본다.
#   칸 = 트랜잭션 × 후보 모양 × 중단 지점(FEATURE_CONTRACT_CHANGE_FAULT → exit 97) × 변조(없음·유실·변조·추가·이중 중단·기록 스키마·읽기 쓰기 실패).
#   읽기·쓰기 실패(io:)는 다음 복구 한 번에만 건다. 실패한 복구는 멈추거나 오류로 끝나도 되지만 권위 기록(원장·적용 이력·요청·초안)을 잃으면 안 된다 — 실패를 걷은 복구가 끝까지 가야 한다.
#   판정은 테스트가 따로 계산한다: 활성 마커가 사라졌으면 완료 증거가 전부 맞아야 하고, 남았으면 멈춤(반환 1)이어야 하며
#   바꾼 것을 되돌린 뒤 다시 복구하면 끝나야 한다. 보관은 끝난 직후 복원이 보관 전 바이트를 그대로 돌려줘야 한다.
#   판정은 구현의 대조 방식을 따라 하지 않는다: 기록 파일은 줄·객체 단위로 온전한지 보고(grep 으로 ID 만 찾지 않는다), 기록의 MISSING 은 그 경로에 파일이 없다는 뜻으로 본다.
#   러너가 각 트랜잭션을 별도 묶음으로 돌린다. 직접 호출의 ONLY 필터도 유지한다.
#   묶음별 CPU 한도를 지키도록 보관·되돌림은 픽스처, 복원은 변조, 적용 완료는 픽스처와 중단 지점으로 나눈다.
# smoke-shards: hold-a | hold-b | restore-a | restore-b | restore-c | apply-a | apply-b | apply-c | rollback-a | rollback-b | rollback-c | ledger-lf
# =============================================================
set -u
PROJECT_SRC="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
SKILL_SRC="$PROJECT_SRC/.claude/skills/feature"
source "$PROJECT_SRC/tests/case-select.sh"
source "$PROJECT_SRC/tests/config-fixture.sh"
TMP="${TMPDIR:-/tmp}/feature-smoke-cc-txn-$$"
mkdir -p "$TMP" && TMP="$(cd "$TMP" && pwd -P)"
[ -n "${SMOKE_KEEP:-}" ] || trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[SMOKE PASS] $*"; }
sha() { if command -v sha256sum >/dev/null 2>&1; then sha256sum; else shasum -a 256; fi | awk '{print $1}'; }
fsha() { if [ -f "$1" ]; then sha < "$1"; fi; }   # 없으면 빈 값
one() { [ "$(jq -s 'length' "$1" 2>/dev/null)" = 1 ]; }   # 온전한 JSON 값 하나뿐인 파일인가(뒤에 붙은 쓰레기·두 번째 값 거부)
prefix_is() { # 원장 ledger-JSON — 원장의 앞 lines 줄이 ledger 의 지문 그대로인가
  [ "$( { [ ! -f "$1" ] || head -n "$(jq -r .lines <<< "$2")" "$1"; } | sha)" = "$(jq -r .prefix_sha256 <<< "$2")" ]
}

P="$TMP/p"; FIX="$TMP/fix"; AW="$P/.agent-work"; UNDO="$TMP/undo"; HELD=""
mkdir -p "$P/.claude/skills" "$P/.claude/hooks" "$FIX"
cp -R "$SKILL_SRC" "$P/.claude/skills/feature" && config_fixture_reset "$P/.claude/skills/feature/config.sh" || fail "스킬 복사 실패"
echo "core rules" > "$P/.claude/hooks/core_rules.md"
CFG="$P/.claude/skills/feature/config.sh"
sed -i.bak "s|^CLAUDE_BACKEND=.*|CLAUDE_BACKEND=\"legacy_cli\"|; s|^CLAUDE_BIN=.*|CLAUDE_BIN=\"$TMP/bin/claude\"|; s|^CODEX_BACKEND=.*|CODEX_BACKEND=\"legacy_exec\"|; s|^CODEX_BIN=.*|CODEX_BIN=\"$TMP/bin/codex\"|; s/^TEST_CMD=.*/TEST_CMD=\"true\"/; s/^LINT_CMD=.*/LINT_CMD=\"true\"/; \
  s|^DESIGNER_CLI=.*|DESIGNER_CLI=\"claude\"|; s|^VALIDATOR_CLI=.*|VALIDATOR_CLI=\"codex\"|; s|^WORKER_CLI=.*|WORKER_CLI=\"codex\"|; s|^REVIEWER_CLI=.*|REVIEWER_CLI=\"codex\"|; s|^FIXER_CLI=.*|FIXER_CLI=\"claude\"|" "$CFG" && rm -f "$CFG.bak"
sed -i.bak 's|^BASELINE_CHECK=.*|BASELINE_CHECK="0"|' "$CFG" && rm -f "$CFG.bak"

export CC_DETAIL="$TMP/detail"
# 읽기·쓰기 실패 주입(CC_IO=<명령>:<경로 조각>): 인자에 그 조각이 든 호출만 실패한다. 읽기(cat·awk·tail)는 첫 줄만 내고, cp 는 첫 줄만 쓰고, mv 는 아무것도 하지 않고 실패한다
cat > "$TMP/io.sh" <<'IO'
if [ -n "${CC_IO:-}" ]; then
  _io_pat="${CC_IO#*:}"
  _io_hit() { case " $* " in *"$_io_pat"*) return 0;; esac; return 1; }
  case "${CC_IO%%:*}" in
    mv) mv() { ! _io_hit "$@" || return 1; command mv "$@"; };;
    cp) cp() { if _io_hit "$@"; then command head -n 1 "$1" > "$2"; return 1; fi; command cp "$@"; };;
    cat) cat() { if _io_hit "$@"; then command cat "$@" | command head -n 1; return 1; fi; command cat "$@"; };;
    awk) awk() { if _io_hit "$@"; then command awk "$@" | command head -n 1; return 1; fi; command awk "$@"; };;
    tail) tail() { if _io_hit "$@"; then command tail "$@" | command head -n 1; return 1; fi; command tail "$@"; };;
  esac
fi
IO
cc() { # 함수 [인자…] — $P 에서 모듈만 불러 한 함수를 돈다. 반환 코드 그대로, CONTRACT_CHANGE_DETAIL → $CC_DETAIL
  : > "$CC_DETAIL"
  ( cd "$P" && FEATURE_ID=fx CC_IO="${CC_IO:-}" bash -c 'S=.claude/skills/feature/scripts; source "$S/lib/bootstrap.sh" >/dev/null 2>&1; source "$S/contract-change.sh"; source "$0"
      rc=0; "$@" || rc=$?; printf "%s" "${CONTRACT_CHANGE_DETAIL:-}" > "$CC_DETAIL"; exit "$rc"' "$TMP/io.sh" "$@" ) > "$TMP/cc.out" 2>&1
}
cc true || fail "모듈을 불러오지 못함: $(cat "$TMP/cc.out")"
want() { smoke_case "$1" && { [ -n "${SMOKE_CASES:-}" ] || [ -z "${ONLY:-}" ] || [ "$ONLY" = "$1" ]; }; }
parts() { # 묶음-이름 "a 의 목록…" "b 의 목록…" ["c 의 목록…"] → 이 실행이 맡은 목록
  local name="$1" out="" s; shift
  for s in a b c; do [ "$#" -gt 0 ] || break; ! want "$name-$s" || out="$out $1"; shift; done
  printf '%s' "$out"
}
parts_wanted() { want "$1-a" || want "$1-b" || { [ "${2:-2}" = 3 ] && want "$1-c"; }; } # 묶음-이름 [몫 수]
parts_done() { local s; for s in a b c; do ! smoke_case "$1-$s" || ! want "$1-$s" || smoke_case_done "$1-$s"; done; }

# ---------- 픽스처 ----------
JL() { local i; for i in $(seq "$1" "$2"); do printf '{"type":"USER_DECISION","id":"UD-%03d","scope":"impl","question":"Q%d?","answer":"yes"}\n' "$i" "$i"; done; }
ledger() { jq -ncS --argjson l "$2" --arg p "$( { [ ! -f "$1" ] || head -n "$2" "$1"; } | sha)" '{lines:$l, prefix_sha256:$p}'; }   # 원장 줄수
put_state() { jq -n --arg c "$(fsha "$1/feature-contract.json")" --argjson j "$2" '{version:1, canonical_sha256:$c, request_txt_sha256:null, journal:$j, pending:null}' > "$1/contract-state.json"; }
C0='{"contract":"C0"}'; C1='{"contract":"C1"}'
C0SHA="$(printf '%s\n' "$C0" | sha)"; C1SHA="$(printf '%s\n' "$C1" | sha)"
M_BEFORE="$(printf '%064d' 7)"

mk_hold() { # 모양 — 보관·복원의 후보: draft(초안만) · decisions(원장 줄만) · both · nojournal(원장 없음 + 초안) · nobase(기준 sha 없는 초안)
  local d="$FIX/hold-$1" lines=2 draft=1 base=1
  mkdir -p "$d"; printf '%s\n' "$C0" > "$d/feature-contract.json"
  case "$1" in
    draft) JL 1 2 > "$d/decisions.jsonl";;
    decisions) JL 1 3 > "$d/decisions.jsonl"; draft=0; base=0;;
    both) JL 1 3 > "$d/decisions.jsonl";;
    nojournal) lines=0;;
    nobase) JL 1 2 > "$d/decisions.jsonl"; base=0;;
  esac
  [ "$draft" = 0 ] || printf 'draft of %s\n' "$1" > "$d/contract-draft.toon"
  [ "$base" = 0 ] || printf '%s\n' "$C0SHA" > "$d/contract-draft.base"
  put_state "$d" "$(ledger "$d/decisions.jsonl" "$lines")"
}
mk_txn() { # 종류(apply|rb) 모양 — 적용 완료(COMMITTED, finish 전) 또는 되돌림(PREPARED, 적용 전 정본) 직전의 기록
  local kind="$1" shape="$2" d="$FIX/$1-$2" snap draft=true req=rq1 relock=false gt="" jsha dsha=MISSING fds=MISSING bsha=MISSING body id l0 l1 locks='{}'
  snap="$d/contract-change/txn-input"; mkdir -p "$snap" "$d/contract-change/plans"
  JL 1 3 > "$d/decisions.jsonl"; cp "$d/decisions.jsonl" "$snap/decisions.jsonl"; jsha="$(fsha "$snap/decisions.jsonl")"
  l0="$(ledger "$d/decisions.jsonl" 2)"; l1="$(ledger "$d/decisions.jsonl" 3)"
  case "$shape" in min|decisions) draft=false;; esac
  case "$shape" in min|noreq|decisions) req="";; esac
  if [ "$draft" = true ]; then
    printf 'draft %s\n' "$shape" > "$TMP/d.toon"; dsha="$(fsha "$TMP/d.toon")"; fds="$dsha"
    [ "$shape" != swapped ] || { printf 'draft swapped after planning\n' > "$TMP/d.toon"; fds="$(fsha "$TMP/d.toon")"; }   # 계획 뒤 바뀐 초안이 고정됐다(계획 지문 ≠ 고정 지문)
    if [ "$shape" != nobase ]; then printf '%s\n' "$C0SHA" > "$TMP/d.base"; bsha="$(fsha "$TMP/d.base")"; fi
  fi
  if [ "$kind" = apply ] && [ "$shape" = full ]; then
    relock=true
    printf '{"units":"locked"}\n' > "$d/implementation-units.lock.json"; printf '{"scope":"locked"}\n' > "$d/feature-scope.lock.json"
    locks="$(jq -nc --arg u "$(fsha "$d/implementation-units.lock.json")" --arg s "$(fsha "$d/feature-scope.lock.json")" '{"implementation-units.lock.json":$u, "feature-scope.lock.json":$s}')"
    jq -n '{version:2, event_id:"E1", next_step:"WAITING_USER", gaps:[{key:"g1"}]}' > "$d/doc-gap-resume.json"
    gt="fx:E1:$(fsha "$d/doc-gap-resume.json")"
  fi
  # 승인 계획의 조치는 기록의 조치와 같다(요청 폐기·DOC_GAP 닫기·lock 재확정) — 완료·되돌림은 둘이 같을 때만 진행한다
  body="$(jq -nc --argjson l0 "$l0" --argjson locks "$locks" --argjson new "$(tail -n 1 "$d/decisions.jsonl")" --argjson draft "$draft" --arg b "$C0SHA" --arg c "$C1SHA" --arg j "$jsha" --arg ds "$dsha" --arg bs "$bsha" --arg req "$req" --arg gt "$gt" --argjson relock "$relock" \
    '{verdict:"APPROVAL_REQUIRED", binding:{draft:$draft, base_canonical_sha256:$b, candidate_canonical_sha256:$c, candidate_decisions:[$new], inputs:{ledger:$l0, checkpoints:$locks, journal_sha256:$j, draft_sha256:$ds, draft_base_sha256:$bs}},
      protected:[], effects:{}, blocked:[],
      actions:[ (if $req == "" then empty else {action:"DISCARD_PREPARED_REQUEST", request_id:$req, slot:"worker", pre_tree:"fixture"} end),
                (if $gt == "" then empty else {action:"SUPERSEDE_DOC_GAP", target:$gt, step:"WAITING_USER", keys:"g1"} end),
                (if $relock then {action:"RELOCK_PROJECTION", units_lock_changed:true, scope_lock_changed:true} else empty end) ]}')"
  id="$(jq -cS '{verdict, binding, protected, effects, blocked, actions}' <<< "$body" | sha)"
  jq --arg id "$id" '. + {version:1, plan_id:$id}' <<< "$body" > "$d/contract-change/plans/$id.json"
  if [ -n "$req" ]; then
    mkdir -p "$d/native-agent/requests"
    jq -n --arg id "$req" '{request_id:$id, state:"HELD_FOR_CONTRACT_CHANGE"}' > "$d/native-agent/requests/$req.json"
    jq -n --arg id "$req" --arg p "$AW/native-agent/requests/$req.json" '{request_id:$id, request_path:$p}' > "$d/native-agent/pending.json"
  fi
  if [ "$kind" = apply ]; then
    printf '%s\n' "$C1" > "$d/feature-contract.json"; put_state "$d" "$l1"
  else
    printf '%s\n' "$C0" > "$d/feature-contract.json"; put_state "$d" "$l0"
    [ "$draft" = false ] || cp "$TMP/d.toon" "$snap/contract-draft.toon"
    [ ! -f "$TMP/d.base" ] || [ "$draft" = false ] || [ "$shape" = nobase ] || cp "$TMP/d.base" "$snap/contract-draft.base"
  fi
  rm -f "$TMP/d.toon" "$TMP/d.base"
  ab='{"lines":0,"sha256":"MISSING"}'   # 앞선 계획들의 적용 이력 — full·rb 는 두 줄이 있고, min 은 이력 파일이 없다
  if [ "$shape" != min ]; then
    for p in 11 12; do jq -nc --arg p "$(printf '%064d' "$p")" --arg c "$C0SHA" '{plan_id:$p, canonical_sha256:$c, applied_at:"t"}'; done > "$d/contract-change/applied.jsonl"
    ab="$(jq -nc --arg s "$(fsha "$d/contract-change/applied.jsonl")" '{lines:2, sha256:$s}')"
  fi
  jq -n --argjson ab "$ab" --arg id "$id" --arg phase "$([ "$kind" = apply ] && echo COMMITTED || echo PREPARED)" --arg b "$C0SHA" --arg c "$C1SHA" --argjson draft "$draft" \
    --argjson l0 "$l0" --argjson l1 "$l1" --arg snap ".agent-work/contract-change/txn-input" --arg req "$req" --arg rp "$AW/native-agent/requests/$req.json" \
    --argjson relock "$relock" --arg m "$M_BEFORE" --argjson locks "$locks" --arg gt "$gt" --arg j "$jsha" --arg ds "$dsha" --arg fds "$fds" --arg bs "$bsha" \
    '{version:2, plan_id:$id, phase:$phase, base_canonical_sha256:$b, candidate_canonical_sha256:$c, draft:$draft, ledger_before:$l0, ledger_after:$l1,
      input_dir:$snap, request_id:(if $req == "" then null else $req end), request_path:(if $req == "" then null else $rp end), relock:$relock,
      doc_gap_target:(if $gt == "" then null else $gt end), inputs:{journal_sha256:$j, draft_sha256:$ds, draft_base_sha256:$bs},
      fixed:{draft_sha256:$fds, base_sha256:$bs}, applied_before:$ab,
      steps:(["INPUT_FIXED"] + (if $req == "" then [] else ["REQUEST_HELD"] end) + (if $phase == "COMMITTED" then ["LEDGER_COMMITTED"] else [] end)), started_at:"t"}
     | if $relock then . + {manifests_before:$m, relock_locks:$locks} else . end' > "$d/contract-change/txn.json"
}
use() { rm -rf "$AW" && cp -Rp "$FIX/$1" "$AW" || fail "픽스처 복사 실패: $1"; }
fx() { jq -r "$2" "$FIX/$1/contract-change/txn.json"; }   # 픽스처 기록의 값(코드와 무관한 기대값)

# ---------- 변조와 되돌리기 ----------
undo_reset() { rm -rf "$UNDO"; mkdir -p "$UNDO"; : > "$UNDO/list"; }
keep() { # 파일… — 바꾸기 전 상태(없음 포함)를 한 번만 떠 둔다
  local f n
  for f in "$@"; do
    grep -qxF "$f" "$UNDO/list" && continue
    n="$(awk 'END { print NR }' "$UNDO/list")"
    if [ -e "$f" ]; then cp -Rp "$f" "$UNDO/$n"; else : > "$UNDO/$n.none"; fi
    printf '%s\n' "$f" >> "$UNDO/list"
  done
}
undo() { # 떠 둔 상태로 되돌린다 — 트랜잭션이 그 사이 디렉터리를 옮겼으면 멈춤 안내가 말하는 새 위치(relocate_<트랜잭션>)에 둔다
  local f n=0
  while IFS= read -r f; do
    f="$(relocate_"$TXN" "$f")"; rm -rf "$f"
    [ -e "$UNDO/$n.none" ] || { mkdir -p "$(dirname "$f")"; cp -Rp "$UNDO/$n" "$f"; }
    n=$((n + 1))
  done < "$UNDO/list"
}
op() { # 동작 파일 — 대상이 맞지 않으면 1(해당 없음)
  local o="$1" f="$2" w
  case "$o" in
    del) [ -e "$f" ] || return 1; keep "$f"; rm -rf "$f";;
    tamper) [ -s "$f" ] || return 1; keep "$f"
      case "$f" in *.jsonl) awk 'NR == 1 { sub(/"yes"/, "\"no\"") } 1' "$f" > "$f.t" && mv "$f.t" "$f";; *) printf ' \n' >> "$f";; esac;;
    append) keep "$f"; JL 900 900 >> "$f";;
    new) [ ! -e "$f" ] && [ -d "$(dirname "$f")" ] || return 1; keep "$f"; printf 'foreign draft\n' > "$f";;
    ledger) [ -f "$f" ] || return 1; keep "$f"; jq '.journal.lines += 1' "$f" > "$f.t" && mv "$f.t" "$f";;
    pending) [ -f "$f" ] || return 1; keep "$f"; jq '.pending = {new_sha:"x"}' "$f" > "$f.t" && mv "$f.t" "$f";;
    held) [ -f "$f" ] || return 1; keep "$f"; jq '.state = "HELD_FOR_CONTRACT_CHANGE"' "$f" > "$f.t" && mv "$f.t" "$f";;
    event) [ -f "$f" ] || return 1; keep "$f"; jq '.event_id = "E2"' "$f" > "$f.t" && mv "$f.t" "$f";;
    closure) [ -f "$f" ] || return 1; keep "$f"; jq '.superseded_reason = "explicit user decision (--supersede-doc-gap)"' "$f" > "$f.t" && mv "$f.t" "$f";;   # 같은 event, 다른 닫기 근거
    content) [ -f "$f" ] || return 1; keep "$f"; jq '.gaps += [{key:"g9"}]' "$f" > "$f.t" && mv "$f.t" "$f";;   # 같은 event, 다른 체크포인트 내용
    trail) [ -s "$f" ] || return 1; keep "$f"; printf 'not json\n' >> "$f";;   # 온전한 JSON 뒤에 붙은 쓰레기
    bogus) [ -f "$f" ] || return 1; keep "$f"; jq '.state = "BOGUS"' "$f" > "$f.t" && mv "$f.t" "$f";;   # 알 수 없는 요청 상태
    orphan) [ -f "$f" ] && [ -f "$AW/native-agent/pending.json" ] || return 1; keep "$f" "$AW/native-agent/pending.json"   # pending 포인터 없는 DISPATCHED
      jq '.state = "DISPATCHED"' "$f" > "$f.t" && mv "$f.t" "$f" && rm -f "$AW/native-agent/pending.json";;
    path) [ -f "$f" ] || return 1; keep "$f"; jq '.request_path = "/elsewhere/rq1.json"' "$f" > "$f.t" && mv "$f.t" "$f";;   # 다른 요청 파일을 가리키는 보관 기록
    partial) keep "$f"; mkdir -p "$(dirname "$f")"; printf '{"plan_id":"%s","canonical_sha256":"%s' "$CUR_ID" "${C1SHA:0:9}" >> "$f";;   # 쓰다 끊긴 완료 줄(줄바꿈 없음)
    forge-before|forge-after|garbage|two)
      keep "$f"; mkdir -p "$(dirname "$f")"; w="$(jq -nc --arg id "$CUR_ID" --arg b "$M_BEFORE" '{plan_id:$id, before:$b, after:null}')"
      case "$o" in
        forge-before) jq -nc --arg id "$CUR_ID" --arg b "$(printf '%064d' 0)" '{plan_id:$id, before:$b, after:null}' > "$f";;
        forge-after) jq -nc --arg id "$CUR_ID" --arg b "$M_BEFORE" --arg a "$(printf '%064d' 1)" '{plan_id:$id, before:$b, after:$a}' > "$f";;
        garbage) printf '%s\nnot json\n' "$w" > "$f";;
        two) printf '%s\n%s\n' "$w" "$w" > "$f";;
      esac;;
  esac
}
mutate() { # 이름(대상[+대상]:동작 | none | refault:<중단 지점> | io:<명령>:<경로 조각>) — 0 적용 / 1 해당 없음
  local m="$1" t o p f any=1 rc
  [ "$m" != none ] || return 0
  [ "$m" != io:final ] || { IO_NEXT="mv:$(final_"$TXN")"; return 0; }   # 완료 기록 뒤 마커를 보관하는 마지막 이동만 실패한다
  [ "${m%%:*}" != io ] || { IO_NEXT="${m#io:}"; return 0; }   # 다음 복구 한 번만 그 읽기·쓰기가 실패한다
  if [ "${m%%:*}" = refault ]; then
    FEATURE_CONTRACT_CHANGE_FAULT="${m#refault:}" cc $RECOVER; rc=$?
    case "$rc" in 97|0) return 0;; *) fail "$CELL: 이중 중단 주입 중 반환 $rc — $(cat "$CC_DETAIL")";; esac
  fi
  t="${m%%:*}"; o="${m#*:}"
  for p in $(printf '%s' "$t" | tr '+' ' '); do f="$($TARGET "$p")"; [ -n "$f" ] || continue; op "$o" "$f" && any=0; done
  return "$any"
}

# ---------- 한 칸 ----------
CELLS=0; STOPS=0
pre_recover() { ACT="$(fsha "$AW/contract-draft.toon")|$(fsha "$AW/contract-draft.base")"; }   # 복구 직전 활성 경로(되돌림이 고정하지 않은 파일을 들여놓지 않았는지 본다)
run_cell() { # 트랜잭션 픽스처 중단 변조 — START(첫 동작)·RECOVER(다음 실행의 복구)·TARGET·DONE(완료 증거 판정)·MARKER 는 트랜잭션마다 정한다
  local txn="$1" fix="$2" fault="$3" mut="$4" rc
  CELL="$txn $fix/$fault/$mut"; FIXNAME="$fix"; TXN="$txn"; use "$fix"; undo_reset; prep_"$txn" "$fix" || fail "$CELL: 준비 실패 $(cat "$TMP/cc.out")"
  if [ "$fault" != start ]; then
    FEATURE_CONTRACT_CHANGE_FAULT="$fault" cc ${START/@HELD/$HELD}; rc=$?
    [ "$rc" = 97 ] || { [ "$rc" = 0 ] && return 0; fail "$CELL: 중단 주입 실패(반환 $rc) $(tail -3 "$TMP/cc.out")"; }   # 0: 이 모양에 없는 지점
  fi
  locate_"$txn"
  IO_NEXT=""; mutate "$mut" || return 0
  CELLS=$((CELLS + 1))
  pre_recover; CC_IO="$IO_NEXT" cc $RECOVER; rc=$?
  if [ -e "$MARKER" ]; then
    if [ -n "$IO_NEXT" ]; then   # 읽기·쓰기 실패는 환경 오류(2)나 멈춤(1) — 어느 쪽이든 권위 기록을 잃지 않아야 다음 복구가 끝난다
      [ "$rc" = 1 ] || [ "$rc" = 2 ] || fail "$CELL: 읽기·쓰기 실패에 마커가 남았는데 반환 $rc $(tail -3 "$TMP/cc.out")"
    else
      [ "$rc" = 1 ] && [ -s "$CC_DETAIL" ] || fail "$CELL: 마커가 남았는데 멈춤(1)이 아니다(반환 $rc) $(tail -3 "$TMP/cc.out")"
    fi
    no_record_"$txn" "$fault" || fail "$CELL: 멈췄는데 완료 기록이 생겼다"
    STOPS=$((STOPS + 1)); undo
    pre_recover; cc $RECOVER; rc=$?
    [ "$rc" = 0 ] && [ ! -e "$MARKER" ] || fail "$CELL: 바꾼 것을 되돌린 뒤에도 마치지 못함(반환 $rc): $(cat "$CC_DETAIL")"
  else
    [ "$rc" = 0 ] || fail "$CELL: 마커를 치웠는데 반환 $rc"
  fi
  BAD=""; done_"$txn" "$fix"; [ -z "$BAD" ] || fail "$CELL: 마커를 치웠는데 완료 증거가 다르다 —$BAD"
}
matrix() { # 트랜잭션 "픽스처…" "중단 지점…" "변조…"
  local f t m
  for f in $2; do for t in $3; do for m in $4; do run_cell "$1" "$f" "$t" "$m"; done; done; done
}

# ---------- 보관(HOLD) ----------
#   완료 증거 = 끝난 직후 복원이 보관 전 바이트(원장·초안·기준 sha)를 그대로 돌려준다
pre_bytes() { printf '%s %s %s %s' "$(fsha "$AW/decisions.jsonl")" "$(fsha "$AW/contract-draft.toon")" "$(fsha "$AW/contract-draft.base")" "$(jq -cS .journal "$AW/contract-state.json")"; }   # 원장·초안·기준 sha·ledger
prep_hold() { PRE="$(pre_bytes)"; LED0="$(jq -cS .journal "$AW/contract-state.json")"; }
locate_hold() { HELD="$P/$(jq -r .dest "$AW/contract-change/hold.json")"; MARKER="$AW/contract-change/hold.json"; }
target_hold() {
  case "$1" in
    journal) echo "$AW/decisions.jsonl";; draft) echo "$AW/contract-draft.toon";; base) echo "$AW/contract-draft.base";; state) echo "$AW/contract-state.json";;
    rec) echo "$AW/contract-change/hold.json";;
    held-tail) echo "$HELD/decisions.tail.jsonl";; held-draft) echo "$HELD/contract-draft.toon";; held-base) echo "$HELD/contract-draft.base";;
  esac
}
relocate_hold() { printf '%s' "$1"; }
final_hold() { printf '/hold.json'; }   # 마커를 보관본으로 옮기는 마지막 이동(io:final)
final_restore() { printf '/restore.json'; }
final_apply() { printf 'applied/%s/txn.json' "$CUR_ID"; }
final_rollback() { printf '.agent-work/contract-change/txn.json .agent-work/contract-change/aborted-'; }
relocate_restore() { printf '%s' "$1"; }
relocate_apply() { case "$1" in "$AW/contract-change/txn-input"*) [ -d "$AW/contract-change/txn-input" ] || [ ! -d "$DEST/input" ] || { printf '%s' "$DEST/input${1#"$AW/contract-change/txn-input"}"; return; };; esac; printf '%s' "$1"; }
relocate_rollback() { local i; case "$1" in "$AW/contract-change/txn-input"*) i="$(inp_dir)"; [ -d "$AW/contract-change/txn-input" ] || [ -z "$i" ] || { printf '%s' "$i${1#"$AW/contract-change/txn-input"}"; return; };; esac; printf '%s' "$1"; }
no_record_hold() { [ ! -f "$HELD/hold.json" ]; }
done_hold() {
  # 보관 직후: 활성 경로에 후보가 없고(보관 모양과 무관 — 결정만 보관했어도), ledger 는 보관 전 그대로, 원장은 ledger 의 줄 그대로
  [ ! -e "$AW/contract-draft.toon" ] && [ ! -e "$AW/contract-draft.base" ] || BAD="$BAD 활성 경로에 초안·기준 sha 가 남았다"
  [ "$(jq -cS .journal "$AW/contract-state.json")" = "$LED0" ] || BAD="$BAD ledger 가 보관 전과 다르다"
  [ "$(awk 'END { print NR }' "$AW/decisions.jsonl" 2>/dev/null || echo 0)" = "$(jq -r .lines <<< "$LED0")" ] && prefix_is "$AW/decisions.jsonl" "$LED0" || BAD="$BAD 원장이 ledger 의 줄 그대로가 아니다"
  [ -z "$BAD" ] || return
  cc contract_change_restore "$HELD" || { BAD=" 끝난 보관을 바로 복원할 수 없다($(cat "$CC_DETAIL"))"; return; }
  [ "$(pre_bytes)" = "$PRE" ] || BAD=" 복원 결과가 보관 전 바이트와 다르다"
}
HOLD_MUTS="none journal:del journal:tamper journal:append draft:del draft:tamper draft:new base:del base:tamper base:new state:ledger held-tail:del held-tail:tamper
  held-draft:del held-draft:tamper held-base:del held-base:tamper base+held-base:del journal+held-tail:del refault:after-hold-draft refault:after-hold-base
  rec:trail io:awk:decisions.jsonl io:tail:decisions.jsonl io:mv:contract-draft io:final"
if parts_wanted hold; then
  for s in draft decisions both nojournal nobase; do mk_hold "$s"; done
  START=contract_change_hold; RECOVER=contract_change_hold_recover; TARGET=target_hold
  matrix hold "$(parts hold "hold-draft hold-both" "hold-decisions hold-nojournal hold-nobase")" "after-hold-record after-hold-truncate after-hold-draft after-hold-base" "$HOLD_MUTS"
  pass "보관: ${CELLS}칸(멈춤 $STOPS) — 마커를 치웠으면 바로 복원이 보관 전 바이트 그대로, 남겼으면 멈춤이고 되돌리면 마친다"
  # 초안 없이 남은 기준 sha 는 옮길 단위가 아니다 — 보관을 시작하면 끝낼 수 없으니 아무것도 바꾸지 않고 거부한다
  use hold-decisions; printf '%s\n' "$C0SHA" > "$AW/contract-draft.base"; PRE="$(pre_bytes)"
  cc contract_change_hold; rc=$?
  [ "$rc" = 1 ] && grep -q '기준 sha' "$CC_DETAIL" && [ ! -e "$AW/contract-change/hold.json" ] && [ ! -d "$AW/contract-change/held" ] && [ "$(pre_bytes)" = "$PRE" ] \
    || fail "보관: 초안 없는 기준 sha 를 거부하지 않았거나 무언가 바꿨다(반환 $rc) $(cat "$CC_DETAIL")"
  pass "보관: 초안 없는 기준 sha 는 아무것도 바꾸지 않고 거부"
  parts_done hold
fi

# ---------- 복원(RESTORE) ----------
#   완료 증거 = 원장·초안·기준 sha 가 보관 전 바이트 그대로이고 완료 표시(restored.json)가 있다
prep_restore() {
  PRE="$(pre_bytes)"
  cc contract_change_hold || return 1
  HELD="$(cd "$AW/contract-change/held" && ls -d -- */ | head -1)"; HELD="$AW/contract-change/held/${HELD%/}"
}
locate_restore() { MARKER="$AW/contract-change/restore.json"; }
target_restore() {
  case "$1" in
    rec) echo "$AW/contract-change/restore.json";; held-rec) echo "$HELD/hold.json";; marked) echo "$HELD/restored.json";;
    *) target_hold "$1";;
  esac
}
no_record_restore() { [ "$1" = after-restore-marked ] || [ "$IO_NEXT" = "mv:$(final_restore)" ] || [ ! -f "$HELD/restored.json" ]; }   # io:final 은 완료 표시 뒤 마커 이동만 실패한다
done_restore() {
  # 완료 표시는 이 보관본·이 보관 기록을 가리키는 온전한 객체 하나다
  one "$HELD/restored.json" && [ "$(jq -r '.dest + "|" + .hold_sha256 + "|" + (.restored_at | type)' "$HELD/restored.json")" = "$HELD|$(fsha "$HELD/hold.json")|string" ] \
    || BAD="$BAD 완료 표시(restored.json)"
  [ "$(pre_bytes)" = "$PRE" ] || BAD="$BAD 원장·초안·기준 sha·ledger 가 보관 전과 다르다(보관 때 없던 파일이 생긴 것 포함)"
}
# 픽스처별로 적용 가능한 변조 수가 달라서 다섯 모양에 같은 변조 묶음을 적용한다.
RESTORE_MUTS="$(parts restore \
  "none journal:del draft:del base:del held-tail:del held-draft:del rec:trail refault:after-restore-base io:cat:decisions.jsonl" \
  "state:ledger journal:tamper draft:tamper base:tamper held-tail:tamper held-base:del held-rec:trail refault:after-restore-marked io:cp:decisions.jsonl" \
  "journal:append draft:new base:new held-draft:tamper held-base:tamper marked:trail io:cat:decisions.tail.jsonl io:mv:contract-draft io:final")"
if parts_wanted restore 3; then
  CELLS=0; STOPS=0
  for s in draft decisions both nojournal nobase; do [ -d "$FIX/hold-$s" ] || mk_hold "$s"; done
  START="contract_change_restore @HELD"; RECOVER=contract_change_restore_recover; TARGET=target_restore
  matrix restore "hold-draft hold-decisions hold-both hold-nojournal hold-nobase" "after-restore-record after-restore-journal after-restore-draft after-restore-base after-restore-marked" "$RESTORE_MUTS"
  pass "복원: ${CELLS}칸(멈춤 $STOPS) — 마커를 치웠으면 원장·초안·기준 sha 가 보관 전 그대로, 남겼으면 멈춤이고 되돌리면 마친다"
  parts_done restore
fi

# ---------- 적용 완료(APPLY, 커밋 뒤 남은 단계) ----------
#   완료 증거 = 승인 계획 사본·정본·ledger·수용 marker·요청 종결·재확정 기록·lock 보관·입력 사본·DOC_GAP 전이·완료 기록
prep_apply() { CUR_ID="$(fx "$1" .plan_id)"; DEST="$AW/contract-change/applied/$CUR_ID"; }
locate_apply() { MARKER="$AW/contract-change/txn.json"; }
target_apply() {
  case "$1" in
    plan) echo "$AW/contract-change/plans/$CUR_ID.json";; plancopy) echo "$DEST/plan.json";;
    canonical) echo "$AW/feature-contract.json";; state) echo "$AW/contract-state.json";; journal) echo "$AW/decisions.jsonl";;
    pointer) echo "$AW/native-agent/pending.json";; request) [ "$(fx "$FIXNAME" '.request_id // ""')" = "" ] || echo "$AW/native-agent/requests/rq1.json";;
    abandoned) [ "$(fx "$FIXNAME" '.request_id // ""')" = "" ] || echo "$AW/native-agent/abandoned/rq1.pending.json";;
    rebase) [ "$(fx "$FIXNAME" .relock)" = true ] && echo "$DEST/manifests-rebase.json";;
    lock) [ "$(fx "$FIXNAME" .relock)" = true ] && echo "$DEST/implementation-units.lock.json";;
    input) if [ -d "$DEST/input" ]; then echo "$DEST/input"; else echo "$AW/contract-change/txn-input"; fi;;
    input-journal) if [ -d "$DEST/input" ]; then echo "$DEST/input/decisions.jsonl"; else echo "$AW/contract-change/txn-input/decisions.jsonl"; fi;;
    gap) [ -n "$(fx "$FIXNAME" '.doc_gap_target // ""')" ] && echo "$AW/doc-gap-resume.json";;
    gapcopy) [ -n "$(fx "$FIXNAME" '.doc_gap_target // ""')" ] && echo "$DEST/doc-gap-before.json";;
    applied) echo "$AW/contract-change/applied.jsonl";; txn) echo "$AW/contract-change/txn.json";;
  esac
}
no_record_apply() { [ ! -f "$DEST/txn.json" ]; }
applied_once() { # 완료 기록이 줄바꿈으로 끝나는 온전한 JSON 객체 줄의 모음이고, 이 계획의 줄이 정확히 하나이며 승인한 후보 정본을 가리키는가
  local a="$AW/contract-change/applied.jsonl"
  [ -f "$a" ] && [ -s "$a" ] && [ -z "$(tail -c 1 "$a")" ] || return 1
  jq -Rne --arg id "$CUR_ID" --arg c "$C1SHA" '[inputs | try fromjson catch "BAD"] as $r
    | all($r[]; type == "object") and ([$r[] | select(.plan_id == $id)] | length == 1 and .[0].canonical_sha256 == $c)' "$a" >/dev/null
}
done_apply() {
  local f="$1" n g o
  one "$DEST/txn.json" && [ "$(jq -r .phase "$DEST/txn.json")" = DONE ] || BAD="$BAD 완료 기록(txn DONE)"
  applied_once || BAD="$BAD applied.jsonl(이 계획의 온전한 줄 하나)"
  # 앞선 계획들의 적용 이력은 바이트 그대로 앞에 남고, 이 계획의 줄 하나만 더해진다
  if [ -f "$FIX/$f/contract-change/applied.jsonl" ]; then
    [ "$(head -n 2 "$AW/contract-change/applied.jsonl" 2>/dev/null | sha)" = "$(fsha "$FIX/$f/contract-change/applied.jsonl")" ] && [ "$(awk 'END { print NR }' "$AW/contract-change/applied.jsonl")" = 3 ] \
      || BAD="$BAD 앞선 적용 이력"
  else
    [ "$(awk 'END { print NR }' "$AW/contract-change/applied.jsonl" 2>/dev/null)" = 1 ] || BAD="$BAD 적용 이력 줄 수"
  fi
  one "$DEST/plan.json" && [ "$(jq -cS '{verdict, binding, protected, effects, blocked, actions}' "$DEST/plan.json" | sha)" = "$CUR_ID" ] || BAD="$BAD 승인 계획 사본"
  [ "$(fsha "$AW/feature-contract.json")" = "$C1SHA" ] || BAD="$BAD 정본"
  [ "$(jq -cS .journal "$AW/contract-state.json")" = "$(fx "$f" '.ledger_after | tojson' | jq -cS .)" ] && [ "$(jq -r '.pending == null' "$AW/contract-state.json")" = true ] || BAD="$BAD ledger·수용 marker"
  prefix_is "$AW/decisions.jsonl" "$(fx "$f" '.ledger_after | tojson')" || BAD="$BAD 활성 원장(ledger_after 의 앞 줄)"
  if [ "$(fx "$f" '.request_id // ""')" != "" ]; then
    one "$AW/native-agent/requests/rq1.json" && one "$AW/native-agent/abandoned/rq1.pending.json" \
      && [ "$(jq -r '.request_id + "|" + .state + "|" + (.superseded_by_plan // "")' "$AW/native-agent/requests/rq1.json")" = "rq1|ABANDONED|$CUR_ID" ] \
      && [ "$(jq -r '.request_id + "|" + .request_path' "$AW/native-agent/abandoned/rq1.pending.json")" = "rq1|$AW/native-agent/requests/rq1.json" ] \
      && [ "$(jq -r '.request_id // ""' "$AW/native-agent/pending.json" 2>/dev/null)" != rq1 ] || BAD="$BAD 요청 종결"
  fi
  if [ "$(fx "$f" .relock)" = true ]; then
    [ "$(jq -s 'length' "$DEST/manifests-rebase.json" 2>/dev/null)" = 1 ] \
      && [ "$(jq -cS . "$DEST/manifests-rebase.json")" = "$(jq -ncS --arg id "$CUR_ID" --arg b "$M_BEFORE" '{plan_id:$id, before:$b, after:null}')" ] || BAD="$BAD 재확정 기록"
    for n in implementation-units.lock.json feature-scope.lock.json; do
      [ ! -e "$AW/$n" ] && [ "$(fsha "$DEST/$n")" = "$(fx "$f" ".relock_locks[\"$n\"]")" ] || BAD="$BAD lock 보관($n)"
    done
  fi
  [ ! -e "$AW/contract-change/txn-input" ] && [ "$(fsha "$DEST/input/decisions.jsonl")" = "$(fx "$f" .inputs.journal_sha256)" ] || BAD="$BAD 입력 사본"
  if [ -n "$(fx "$f" '.doc_gap_target // ""')" ]; then
    # 승인한 체크포인트(픽스처 원본)에서 닫기 전이만 더해졌는가: 내용은 그대로, 닫기 전 단계가 원본 단계, 닫기 근거가 이 계획
    g="$AW/doc-gap-resume.json"; o="$FIX/$f/doc-gap-resume.json"; n='del(.next_step, .updated_at, .superseded_from, .superseded_reason)'
    one "$g" && [ "$(jq -r '.next_step + "|" + .superseded_from' "$g")" = "SUPERSEDED|$(jq -r .next_step "$o")" ] \
      && [ "$(jq -cS "$n" "$g")" = "$(jq -cS "$n" "$o")" ] && jq -e --arg id "$CUR_ID" '.superseded_reason | type == "string" and contains($id)' "$g" >/dev/null \
      || BAD="$BAD DOC_GAP 전이"
  fi
}
APPLY_MUTS="none plan+plancopy:del plancopy:tamper plan+plancopy:trail canonical:tamper state:ledger state:pending journal:del journal:tamper pointer:del request:held request:del abandoned:del
  rebase:forge-before rebase:forge-after rebase:garbage rebase:two rebase:del lock:del lock:tamper input:del input-journal:tamper
  gap:del gap:event gap:closure gap:content gapcopy:del applied:del applied:partial refault:after-gap-supersede refault:after-applied-record
  txn:trail request:trail pointer:trail abandoned:trail abandoned:path io:cat:applied.jsonl io:cp:applied.jsonl io:cp:plans/ io:cp:doc-gap-resume io:mv:txn-input io:final"
# 기록의 조치와 pending 포인터 — 멈춘 복구가 무엇을 바꾸면 안 되는지는 테스트가 따로 본다
quiet_state() { # 요청·pending·체크포인트·lock·적용 이력·ledger·원장·정본·초안·입력 사본·완료 기록 디렉터리
  local f
  for f in native-agent/requests/rq1.json native-agent/pending.json doc-gap-resume.json implementation-units.lock.json feature-scope.lock.json \
           contract-change/applied.jsonl contract-state.json decisions.jsonl feature-contract.json contract-draft.toon contract-draft.base; do printf '%s %s\n' "$f" "$(fsha "$AW/$f")"; done
  ( cd "$AW/contract-change" && find txn-input applied -type f 2>/dev/null | LC_ALL=C sort; ls -d aborted-* 2>/dev/null )
}
marker_case() { # 픽스처 트랜잭션 jq-변경 — 승인 계획과 다른 기록은 아무것도 바꾸지 않고 멈추고(1), 기록을 되돌리면 마친다
  local fx="$1" txn="$2" chg="$3" t="$AW/contract-change/txn.json" rc s0
  use "$fx"; prep_"$txn" "$fx"; cp "$t" "$TMP/txn.keep"
  jq "$chg" "$TMP/txn.keep" > "$t" || fail "$fx: 기록 변경 실패 $chg"
  s0="$(quiet_state)"; cc contract_change_recover; rc=$?
  [ "$rc" = 1 ] && [ -s "$CC_DETAIL" ] && [ -f "$t" ] && [ "$(quiet_state)" = "$s0" ] || fail "$fx: 기록 변경($chg)에 아무것도 바꾸지 않고 멈추지 않음(반환 $rc) $(cat "$CC_DETAIL")"
  cp "$TMP/txn.keep" "$t"; pre_recover; cc contract_change_recover; rc=$?
  [ "$rc" = 0 ] && [ ! -e "$t" ] || fail "$fx: 기록($chg)을 되돌린 뒤 마치지 못함(반환 $rc) $(cat "$CC_DETAIL")"
  BAD=""; done_"$txn" "$fx"; [ -z "$BAD" ] || fail "$fx: 기록($chg)을 되돌린 뒤 완료 증거가 다르다 —$BAD"
}
pointer_case() { # 픽스처 트랜잭션 copy|trail — pending 이 같은 ID 의 다른 파일을 가리키거나 뒤에 쓰레기가 붙었다
  local fx="$1" txn="$2" how="$3" t="$AW/contract-change/txn.json" req="$AW/native-agent/requests/rq1.json" ptr="$AW/native-agent/pending.json" r0 p0 rc
  use "$fx"; prep_"$txn" "$fx"; cp "$req" "$req.copy"; cp "$ptr" "$TMP/ptr.keep"
  case "$how" in copy) jq '.request_path += ".copy"' "$TMP/ptr.keep" > "$ptr";; trail) printf 'not json\n' >> "$ptr";; esac
  r0="$(fsha "$req")"; p0="$(fsha "$ptr")"; cc contract_change_recover; rc=$?
  [ "$rc" = 1 ] && [ -f "$t" ] && [ "$(fsha "$req")" = "$r0" ] && [ "$(fsha "$req.copy")" = "$r0" ] && [ "$(fsha "$ptr")" = "$p0" ] \
    || fail "$fx: pending($how)을 따라 요청을 바꿨거나 멈추지 않음(반환 $rc) $(cat "$CC_DETAIL")"
  cp "$TMP/ptr.keep" "$ptr"; rm -f "$req.copy"; pre_recover; cc contract_change_recover; rc=$?
  [ "$rc" = 0 ] && [ ! -e "$t" ] || fail "$fx: 포인터($how)를 되돌린 뒤 마치지 못함(반환 $rc) $(cat "$CC_DETAIL")"
  BAD=""; done_"$txn" "$fx"; [ -z "$BAD" ] || fail "$fx: 포인터($how)를 되돌린 뒤 완료 증거가 다르다 —$BAD"
}
if parts_wanted apply 3; then
  CELLS=0; STOPS=0
  for s in full min; do mk_txn apply "$s"; done
  START=contract_change_finish; RECOVER=contract_change_recover; TARGET=target_apply
  ! want apply-a || matrix apply "apply-full" "start after-relock after-abandon-state" "$APPLY_MUTS"
  ! want apply-b || matrix apply "apply-full" "after-gap-supersede after-applied-record after-done" "$APPLY_MUTS"
  ! want apply-c || matrix apply "apply-min" "start after-relock after-abandon-state after-gap-supersede after-applied-record after-done" "$APPLY_MUTS"
  pass "적용 완료: ${CELLS}칸(멈춤 $STOPS) — 마커를 치웠으면 승인 계획·정본·ledger·요청 종결·재확정·lock·입력 사본·DOC_GAP 이 전부 맞고, 남겼으면 멈춤이고 되돌리면 마친다"
  # ledger 커밋이 쓰는 공용 state 쓰기: 있는 state 를 읽다 실패하면 기본값(ledger 0줄)으로 덮지 않고 실패한다
  use apply-full; s0="$(fsha "$AW/contract-state.json")"
  CC_IO=cat:contract-state.json cc contract_state_update '.probe = 1'; rc=$?
  [ "$rc" != 0 ] && [ "$(fsha "$AW/contract-state.json")" = "$s0" ] || fail "적용 완료: state 읽기 실패에 state 를 바꿨다(반환 $rc)"
  pass "적용 완료: state 읽기 실패는 state 를 그대로 두고 실패"
  for chg in 'del(.doc_gap_target)' '.doc_gap_target = null' 'del(.request_id, .request_path)' '.request_id = null | .request_path = null' '.request_path += ".copy"' \
             '.relock = false' 'del(.manifests_before)' 'del(.relock_locks)' 'del(.input_dir)' '.input_dir = ".agent-work/contract-change/other"'; do
    marker_case apply-full apply "$chg"
  done
  pass "적용 완료: 기록의 조치가 승인 계획과 다르면(키 없음·명시적 null·값 변경·고정 입력 경로) 아무것도 바꾸지 않고 멈추고, 되돌리면 마친다"
  for how in copy trail; do pointer_case apply-full apply "$how"; done
  pass "적용 완료: pending 이 같은 ID 의 다른 파일을 가리키거나 뒤에 쓰레기가 붙으면 요청·사본·pending 을 바꾸지 않고 멈추고, 포인터를 되돌리면 마친다"
  # 쓰는 쪽은 복구가 받는 기록만 설치한다 — 빈 지문·빠진 조치 키로 바뀌는 쓰기는 기록을 그대로 둔다
  for chg in '.applied_before.sha256 = ""' 'del(.request_id)' '.ledger_after.prefix_sha256 = ""' '.fixed = {draft_sha256:"", base_sha256:"MISSING"}' '.phase = "OTHER"'; do
    use apply-full; t0="$(fsha "$AW/contract-change/txn.json")"
    cc _contract_change_txn_set "$chg"; rc=$?
    [ "$rc" != 0 ] && [ "$(fsha "$AW/contract-change/txn.json")" = "$t0" ] && ! ls "$AW"/contract-change/txn.json.tmp.* >/dev/null 2>&1 \
      || fail "적용 기록 쓰기: 복구가 거부할 기록($chg)을 설치했다(반환 $rc)"
  done
  pass "적용 기록 쓰기: 복구가 거부할 기록(빈 지문·빠진 키·알 수 없는 단계)은 설치하지 않는다"
  # 적용 전 이력은 적용을 시작하기 전에 한 번 떠서 확정한다: 온전한 JSON 줄의 모음이고 이 계획의 줄이 없을 때만, 줄 수·지문은 그 사본에서
  ab_of() { cc eval "_contract_change_applied_before '$1' '$2' && printf '%s' \"\$CONTRACT_CHANGE_APPLIED_BEFORE\""; }   # 확정한 값은 변수로 받는다(명령 치환이 사유를 잃지 않게)
  use apply-full; prep_apply apply-full; h="$AW/contract-change/applied.jsonl"; h0="$(fsha "$h")"
  ab_of "$CUR_ID" "$C1SHA"; rc=$?
  [ "$rc" = 0 ] && [ "$(jq -cS . "$TMP/cc.out")" = "$(jq -ncS --arg s "$h0" '{lines:2, sha256:$s}')" ] || fail "적용 전 이력: 정상 이력을 확정하지 못함(반환 $rc) $(cat "$TMP/cc.out")"
  CC_IO=cp:applied.jsonl cc _contract_change_applied_before "$CUR_ID" "$C1SHA"; rc=$?
  [ "$rc" = 2 ] && [ "$(fsha "$h")" = "$h0" ] || fail "적용 전 이력: 읽기 실패가 오류(2)가 아니다(반환 $rc)"
  printf '{"incomplete":' >> "$h"; cc _contract_change_applied_before "$CUR_ID" "$C1SHA"; rc=$?
  [ "$rc" = 1 ] && [ -s "$CC_DETAIL" ] || fail "적용 전 이력: 끊긴 줄을 거부하지 않음(반환 $rc)"
  use apply-full; jq -nc --arg id "$CUR_ID" --arg c "$C1SHA" '{plan_id:$id, canonical_sha256:$c, applied_at:"t"}' >> "$h"
  cc _contract_change_applied_before "$CUR_ID" "$C1SHA"; rc=$?; [ "$rc" = 1 ] || fail "적용 전 이력: 이 계획의 줄이 이미 있는데 거부하지 않음(반환 $rc)"
  use apply-full; rm -f "$h"; mkdir "$h"; cc _contract_change_applied_before "$CUR_ID" "$C1SHA"; rc=$?; [ "$rc" = 1 ] || fail "적용 전 이력: 파일이 아닌 이력을 거부하지 않음(반환 $rc)"
  use apply-min; ab_of "$(fx apply-min .plan_id)" "$C1SHA"; rc=$?
  [ "$rc" = 0 ] && [ "$(jq -cS . "$TMP/cc.out")" = '{"lines":0,"sha256":"MISSING"}' ] || fail "적용 전 이력: 이력 없음을 0줄로 확정하지 못함(반환 $rc)"
  pass "적용 전 이력: 정상은 사본의 줄 수·지문, 읽기 실패는 오류, 끊긴 줄·이 계획의 줄·파일 아님은 거부(이력 불변)"
  parts_done apply
fi

# ---------- 되돌림(ROLLBACK, 커밋 전 중단의 복구) ----------
#   완료 증거 = 적용 전 정본·ledger·수용 marker 없음·요청이 보류에서 풀림·초안과 기준 sha 가 한곳에 함께(제자리 또는 보관한 입력 사본)·되돌림 기록
prep_rollback() { CUR_ID="$(fx "$1" .plan_id)"; }
locate_rollback() { MARKER="$AW/contract-change/txn.json"; }
inp_dir() { local d; d="$(cd "$AW/contract-change" && ls -d -- aborted-"$CUR_ID"-input-* 2>/dev/null | head -1)"; [ -z "$d" ] || echo "$AW/contract-change/$d"; }
target_rollback() {
  local i
  case "$1" in
    pointer) echo "$AW/native-agent/pending.json";; request) [ "$(fx "$FIXNAME" '.request_id // ""')" = "" ] || echo "$AW/native-agent/requests/rq1.json";;
    snapdraft) echo "$AW/contract-change/txn-input/contract-draft.toon";; snapbase) echo "$AW/contract-change/txn-input/contract-draft.base";;
    draft) echo "$AW/contract-draft.toon";; canonical) echo "$AW/feature-contract.json";; state) echo "$AW/contract-state.json";; journal) echo "$AW/decisions.jsonl";;
    inpbase) i="$(inp_dir)"; [ -z "$i" ] || echo "$i/contract-draft.base";; txn) echo "$AW/contract-change/txn.json";;
  esac
}
no_record_rollback() { ! ls "$AW/contract-change"/aborted-"$CUR_ID"-[0-9]*.json >/dev/null 2>&1; }
done_rollback() {
  local f="$1" ds bs i n
  n="$(ls "$AW/contract-change"/aborted-"$CUR_ID"-[0-9]*.json 2>/dev/null | wc -l | tr -d ' ')"; [ "$n" = 1 ] || BAD="$BAD 되돌림 기록 ${n}개"
  [ "$(fsha "$AW/feature-contract.json")" = "$C0SHA" ] || BAD="$BAD 정본"
  [ "$(jq -cS .journal "$AW/contract-state.json")" = "$(fx "$f" '.ledger_before | tojson' | jq -cS .)" ] && [ "$(jq -r '.pending == null' "$AW/contract-state.json")" = true ] || BAD="$BAD ledger·수용 marker"
  prefix_is "$AW/decisions.jsonl" "$(fx "$f" '.ledger_before | tojson')" || BAD="$BAD 활성 원장(ledger_before 의 앞 줄)"
  # 보류를 푼 요청은 적용 전 그대로 dispatch 할 수 있어야 한다: 요청 파일이 PREPARED 이고 pending 포인터가 그 요청을 가리킨다
  [ "$(fx "$f" '.request_id // ""')" = "" ] || { one "$AW/native-agent/requests/rq1.json" && one "$AW/native-agent/pending.json" \
    && [ "$(jq -r '.request_id + "|" + .state' "$AW/native-agent/requests/rq1.json")" = "rq1|PREPARED" ] \
    && [ "$(jq -r '.request_id + "|" + .request_path' "$AW/native-agent/pending.json")" = "rq1|$AW/native-agent/requests/rq1.json" ]; } || BAD="$BAD 요청이 PREPARED + pending 포인터가 아니다"
  [ ! -e "$AW/contract-change/txn-input" ] || BAD="$BAD 입력 사본이 활성 경로에 남음"
  ds="$(fx "$f" .fixed.draft_sha256)"; bs="$(fx "$f" .fixed.base_sha256)"; i="$(inp_dir)"
  if [ "$ds" = MISSING ]; then   # 고정한 초안이 없었다 — 되돌림이 아무것도 옮기지 않는다: 활성 경로는 복구 직전 그대로, 입력 사본에 초안·기준 sha 가 없다
    [ "$(fsha "$AW/contract-draft.toon")|$(fsha "$AW/contract-draft.base")" = "$ACT" ] || BAD="$BAD 고정하지 않은 초안·기준 sha 가 활성 경로에 들어왔다"
    [ -z "$i" ] || { [ ! -e "$i/contract-draft.toon" ] && [ ! -e "$i/contract-draft.base" ]; } || BAD="$BAD 고정하지 않은 초안·기준 sha 가 입력 사본에 있다"
    return 0
  fi
  if [ "$(fsha "$AW/contract-draft.toon")" = "$ds" ]; then
    { [ "$bs" = MISSING ] && [ ! -e "$AW/contract-draft.base" ]; } || [ "$(fsha "$AW/contract-draft.base")" = "$bs" ] || BAD="$BAD 초안은 제자리인데 기준 sha 가 아니다"
  elif [ -n "$i" ] && [ "$(fsha "$i/contract-draft.toon")" = "$ds" ]; then
    { [ "$bs" = MISSING ] && [ ! -e "$i/contract-draft.base" ]; } || [ "$(fsha "$i/contract-draft.base")" = "$bs" ] || BAD="$BAD 보관한 입력 사본의 초안과 기준 sha 가 갈라짐"
  else
    BAD="$BAD 고정한 초안이 제자리에도 입력 사본에도 없다"
  fi
}
RB_MUTS="none txn:trail snapdraft:new request:bogus request:orphan request:trail pointer:trail io:mv:contract-draft io:mv:txn-input pointer:del request:held request:del snapdraft:del snapbase:del draft:del draft:tamper draft:new inpbase:del canonical:tamper state:ledger journal:del journal:tamper
  refault:after-rollback-request refault:after-rollback-draft refault:after-rollback-input io:final"
if parts_wanted rollback 3; then
  CELLS=0; STOPS=0
  for s in full nobase decisions noreq swapped; do mk_txn rb "$s"; done
  START=contract_change_recover; RECOVER=contract_change_recover; TARGET=target_rollback
  matrix rollback "$(parts rollback "rb-full rb-nobase" "rb-decisions rb-noreq" "rb-swapped")" "start after-rollback-request after-rollback-draft after-rollback-input" "$RB_MUTS"
  pass "되돌림: ${CELLS}칸(멈춤 $STOPS) — 마커를 치웠으면 적용 전 정본·ledger·요청·초안과 기준 sha 가 일관되고, 남겼으면 멈춤이고 되돌리면 마친다(이중 중단 포함)"
  for chg in 'del(.request_id, .request_path)' '.request_id = null | .request_path = null' '.request_path += ".copy"' 'del(.input_dir)' '.relock = true'; do
    marker_case rb-full rollback "$chg"
  done
  pass "되돌림: 기록의 조치가 승인 계획과 다르면 아무것도 바꾸지 않고 멈추고(보류한 요청을 놓치지 않는다), 되돌리면 마친다"
  for how in copy trail; do pointer_case rb-full rollback "$how"; done
  pass "되돌림: pending 이 같은 ID 의 다른 파일을 가리키거나 뒤에 쓰레기가 붙으면 요청·사본·pending 을 바꾸지 않고 멈추고, 포인터를 되돌리면 마친다"
  parts_done rollback
fi
# 마지막 LF까지 원본 바이트로 대조한다. 재시도는 원본 한 바이트를 복구한 뒤에만 성공해야 한다.
if want ledger-lf; then
lf_bad_setup() { echo "SETUP $*" >&2; cat "$TMP/cc.out" >&2; exit 2; }
mk_txn apply full || lf_bad_setup apply
mk_txn rb full || lf_bad_setup rollback
mk_hold draft || lf_bad_setup draft
log="$AW/contract-change/applied.jsonl"
req="$AW/native-agent/requests/rq1.json"
ptr="$AW/native-agent/pending.json"
file="$AW/decisions.jsonl"
state="$AW/contract-state.json"
failed=0
for op in apply done rollback hold restore; do
  marker="$AW/contract-change/txn.json"
  action=contract_change_recover
  case "$op" in
    apply|done) use apply-full
      if [ "$op" = done ]; then
        FEATURE_CONTRACT_CHANGE_FAULT=after-done cc contract_change_recover
        [ "$?" = 97 ] || lf_bad_setup "$op"
      fi;;
    rollback) use rb-full
      # 활성 원장에는 ledger까지 남긴다. 후보 결정은 고정 사본에만 있다.
      head -n 2 "$file" > "$TMP/pre" && cp "$TMP/pre" "$file" || lf_bad_setup "$op";;
    hold) use hold-draft
      marker="$AW/contract-change/hold.json"
      action=contract_change_hold_recover
      FEATURE_CONTRACT_CHANGE_FAULT=after-hold-record cc contract_change_hold
      [ "$?" = 97 ] || lf_bad_setup "$op";;
    restore) use hold-draft
      marker="$AW/contract-change/restore.json"
      action=contract_change_restore_recover
      prep_restore || lf_bad_setup "$op"
      FEATURE_CONTRACT_CHANGE_FAULT=after-restore-marked cc contract_change_restore "$HELD"
      [ "$?" = 97 ] || lf_bad_setup "$op";;
  esac
  [ -f "$marker" ] && [ -s "$file" ] || lf_bad_setup "$op"
  expect="$(jq -er '.journal.prefix_sha256' "$state")" || lf_bad_setup "$op"
  [ "$(fsha "$file")" = "$expect" ] || lf_bad_setup "$op original-sha"
  size="$(wc -c < "$file")"
  head -c "$((size-1))" "$file" > "$TMP/cut" && cp "$TMP/cut" "$file" || lf_bad_setup "$op"
  cut="$(fsha "$file")"
  [ "$expect" != "$cut" ] && [ "$( { cat "$file"; printf '\n'; } | sha)" = "$expect" ] || lf_bad_setup "$op truncate"
  before="$(fsha "$log")|$(fsha "$req")|$(fsha "$ptr")"
  cc "$action"; rc=$?
  present=no; [ ! -f "$marker" ] || present=yes
  request=none; [ ! -f "$req" ] || request="$(jq -r .state "$req")"
  ok=yes
  [ "$rc" = 1 ] && [ -s "$CC_DETAIL" ] && [ "$present" = yes ] && [ "$(fsha "$file")" = "$cut" ] || ok=no
  if [ "$op" = apply ] || [ "$op" = done ] || [ "$op" = rollback ]; then
    [ "$before" = "$(fsha "$log")|$(fsha "$req")|$(fsha "$ptr")" ] || ok=no
  fi
  retry=skipped
  if [ "$present" = yes ]; then
    printf '\n' >> "$file" || lf_bad_setup "$op repair"
    cc "$action"; retry=$?
    [ "$retry" = 0 ] && [ ! -e "$marker" ] && [ "$(fsha "$file")" = "$expect" ] || ok=no
  fi
  if [ "$ok" = yes ]; then status=PASS; else status=FAIL; failed=$((failed+1)); fi
  printf '%s %s rc=%s marker=%s request=%s retry=%s sha=%s/%s\n' "$status" "$op" "$rc" "$present" "$request" "$retry" "${expect:0:12}" "${cut:0:12}"
done
printf '5 cases, %s failed\n' "$failed"
[ "$failed" = 0 ] || fail "원장 마지막 줄바꿈 검증 실패"
smoke_case_done ledger-lf; fi
pass "smoke-contract-change-txn 전체 통과"
