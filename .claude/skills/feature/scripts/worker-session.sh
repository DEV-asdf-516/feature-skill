#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/worker-session.sh
# Feature Worker 세션 계약 지문·저널(worker-session.json)·handoff 회전·fresh 게이트
# worker-invoke.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
# 전제 전역: FEATURE_WORKER_SESSION·WORKER_SESSION_VERSION(worker-invoke.sh), WORK_DIR 등 러너·테스트가 정한 값.
# =============================================================

# 세션 계약 지문: 워커 규칙(core_rules + conventions + WORKER_SKILLS) + 워커 프롬프트 템플릿(+ 그 고정 역할 지시 prompts/role-rules/) + 결과 스키마.
# 이 중 하나라도 피처 도중 바뀌면 같은 세션을 이어 쓰지 않는다(WORKER_SESSION_MISMATCH — 사용자가 재시작 방식을 명시).
worker_contract_fingerprint() {
  local rules p
  rules="$(load_worker_rules contract)" || return 1   # conventions 는 계약 내용(범위 안 산출물이면 워커 기준선) — 피처가 고친 conventions 로 세션이 끊기지 않는다
  {
    printf 'worker-session-v%s\0%s\0' "$WORKER_SESSION_VERSION" "$rules"
    # 재결속 전 런타임에 공통 지시가 없으면 그 버전의 지문을 그대로 재현한다.
    p=role-rules/worker-reuse.md
    if [ -f "$SKILL_DIR/prompts/$p" ]; then
      printf '%s\0' "$p"; cat "$SKILL_DIR/prompts/$p"; printf '\0'
    fi
    for p in worker-unit.md worker-unit-fix.md worker-fix.md worker-review-gap.md; do
      printf '%s\0' "$p"; cat "$SKILL_DIR/prompts/$p"; printf '\0'
      printf 'role-rules/%s\0' "$p"; cat "$SKILL_DIR/prompts/role-rules/$p"; printf '\0'
    done
    # worker-check-fix.md(프로젝트 빠른 검사 위반 수정)는 FAST_CHECK_CMD 가 설정된 설치에서만 워커에게 간다 — 그때만 세션 계약에 넣는다.
    # 미설정 설치의 지문은 이 프롬프트가 생기기 전과 같아서, 진행 중인 피처가 스킬 업데이트만으로 WORKER_SESSION_MISMATCH 가 되지 않는다.
    # (피처 도중 검사를 새로 설정하면 워커가 받을 수 있는 프롬프트 집합이 달라진 것이므로 기존 규칙대로 세션 전제 불일치다.)
    if [ -n "${FAST_CHECK_CMD:-}" ] && [ -n "${FAST_CHECK_CMD//[[:space:]]/}" ]; then
      printf '%s\0' worker-check-fix.md; cat "$SKILL_DIR/prompts/worker-check-fix.md"; printf '\0'
      printf '%s\0' role-rules/worker-check-fix.md; cat "$SKILL_DIR/prompts/role-rules/worker-check-fix.md"; printf '\0'
    fi
    cat "$WORKER_SCHEMA"
  } | sha256_stdin
}

worker_session_set_id() { # session-id — 확정(수용)된 세션 ID 반영이므로 결속 상태도 함께 true 가 된다
  local journal="$WORK_DIR/worker-session.json"
  jq --arg id "$1" '.session_id=$id | .session_bound=true' "$journal" > "$journal.tmp" && mv "$journal.tmp" "$journal"
}
# role_session_accept 성공 뒤에만 호출된다 — 세션 연결 여부만 기록하고 codex thread_id 는 원장에만 둔다(멱등).
worker_session_mark_bound() {
  local journal="$WORK_DIR/worker-session.json"
  jq -e '.session_bound==true' "$journal" >/dev/null 2>&1 && return 0
  jq '.session_bound=true' "$journal" > "$journal.tmp" && mv "$journal.tmp" "$journal"
}
# 수용 뒤 CLI 세션 파일의 ID 를 저널에 반영한다(claude 만 — codex 는 세션 파일이 없고 thread_id 를 저널에 복사하지 않는다).
worker_session_sync_id() {
  local journal="$WORK_DIR/worker-session.json" sid_file="$WORK_DIR/.session-$FEATURE_WORKER_SESSION"
  [ "$(role_cli WORKER)" = claude ] || return 0
  [ -f "$sid_file" ] || return 0
  [ "$(jq -r '.session_id // ""' "$journal")" = "$(cat "$sid_file")" ] && return 0
  worker_session_set_id "$(cat "$sid_file")"
}
worker_session_note_unit_done() { # unit-id tree
  local journal="$WORK_DIR/worker-session.json"
  [ -f "$journal" ] || return 0
  jq --arg id "$1" --arg tree "$2" '.last_completed_unit_id=$id | .last_completed_tree=$tree' \
    "$journal" > "$journal.tmp" && mv "$journal.tmp" "$journal"
}
# unit 완료 tree 증거(units/<id>/done-tree.json): run_unit 이 done.json 직전에 done.json 과 같은 completed_at 으로 쓴다 — done.json 형식은 그대로 두고
# 완료 시점 tree 를 그 완료 체크포인트에 묶는다. 경계 재평가(worker_rotation_boundary_recheck)가 교체의 source tree 로 쓴다.
worker_unit_done_tree_write() { # unit-id tree completed-at
  local f="$WORK_DIR/units/$1/done-tree.json"
  jq -n --arg id "$1" --arg tree "$2" --arg at "$3" '{version:1, unit_id:$id, completed_at:$at, tree:$tree}' > "$f.tmp" && mv "$f.tmp" "$f"
}
# 그 unit 의 현재 done.json 에 묶인 완료 tree(stdout). 증거가 없거나 형식이 다르거나 done.json 의 completed_at 과 다르거나(다른 시도의 증거) tree 가 저장소에 없으면 실패한다.
worker_unit_done_tree() { # unit-id
  local d="$WORK_DIR/units/$1" at t
  [ -f "$d/done-tree.json" ] && [ -f "$d/done.json" ] || return 1
  at="$(jq -r '.completed_at // ""' "$d/done.json" 2>/dev/null)" && [ -n "$at" ] || return 1
  t="$(jq -r --arg id "$1" --arg at "$at" \
    'select(.version==1 and .unit_id==$id and .completed_at==$at and (.tree|type=="string" and test("^[0-9a-f]{40,64}$"))) | .tree' "$d/done-tree.json" 2>/dev/null)" || return 1
  [ -n "$t" ] && git cat-file -e "$t^{tree}" 2>/dev/null || return 1
  printf '%s' "$t"
}

# ---------- 세션 교체(회전): 논리적 워커는 하나, 물리적 CLI 세션만 unit 경계에서 교체 ----------
# worker-handoff.json (schemas/worker-handoff.schema.json): 세션 이관 '제어' 정보만 담는다 — 구현 사실은 implementation-context.json 이다.
# 교체는 unit 완료(targeted test PASS, done.json 확정) 직후 또는 모든 unit 완료 뒤 후속 워커 호출 직전에만 예약되고, 다음 세대의 첫 호출 전에
# ensure_feature_worker_session 이 스키마·계약 지문·git tree 일치를 검증한 뒤에만 fresh 세션을 만든다.
# version 1 = unit 경계(next_unit), version 2 = 후속 경계(next_site·source_evidence).
worker_handoff_valid_file() { # handoff-path
  [ -f "$1" ] && jq -e '
    type=="object" and (.generation|type=="number" and .>=2)
    and (.last_completed_unit|type=="string" and length>0)
    and (.source_tree|type=="string" and test("^[0-9a-f]{40,64}$"))
    and (.contract_fingerprint|type=="string" and length>0) and (.context_file|type=="string" and length>0)
    and (if .version==1 then ((keys - ["version","generation","last_completed_unit","next_unit","source_tree","contract_fingerprint","context_file"])|length)==0
           and (.next_unit|type=="string" and length>0)
         elif .version==2 then ((keys - ["version","generation","last_completed_unit","next_site","source_tree","source_evidence","contract_fingerprint","context_file"])|length)==0
           and (.next_site as $s | ["verify-fix","check-fix","review-gap"] | index($s)) != null
           and (.source_evidence|type=="object" and ((keys - ["kind","ref"])|length)==0)
           and (.source_evidence.kind as $k | ["approval","doc_gap","unit_done","fixer_round","check_fix","review_gap"] | index($k)) != null
           and (.source_evidence.ref|type=="string" and length>0)
         else false end)' \
    "$1" >/dev/null 2>&1
}

# 세대 하나를 넘긴다: 이관 정보를 쓰고, 은퇴한 세션 기록을 세대 접미사로 보존하고, 저널을 미결속 새 세대로 바꾼다.
worker_session_advance() { # cli last-completed next(unit | site) source-tree contract-fingerprint rotations-entry(null 가능) [evidence-kind evidence-ref — 후속 경계]
  local journal="$WORK_DIR/worker-session.json" handoff="$WORK_DIR/worker-handoff.json" record old_gen new_gen
  old_gen="$(jq -r '.generation // 1' "$journal")"; new_gen=$((old_gen + 1))
  git cat-file -e "$4^{tree}" 2>/dev/null || env_error "세션 교체: 완료 tree 가 유효하지 않음: $4"
  if [ -n "${7:-}" ]; then
    jq -n --argjson gen "$new_gen" --arg last "$2" --arg site "$3" --arg tree "$4" --arg kind "$7" --arg ref "$8" --arg fp "$5" --arg ctx "$IMPL_CONTEXT_FILE" \
      '{version:2, generation:$gen, last_completed_unit:$last, next_site:$site, source_tree:$tree, source_evidence:{kind:$kind, ref:$ref}, contract_fingerprint:$fp, context_file:$ctx}' \
      > "$handoff.tmp" && mv "$handoff.tmp" "$handoff" || env_error "worker-handoff.json 기록 실패"
  else
    jq -n --argjson gen "$new_gen" --arg last "$2" --arg next "$3" --arg tree "$4" --arg fp "$5" --arg ctx "$IMPL_CONTEXT_FILE" \
      '{version:1, generation:$gen, last_completed_unit:$last, next_unit:$next, source_tree:$tree, contract_fingerprint:$fp, context_file:$ctx}' \
      > "$handoff.tmp" && mv "$handoff.tmp" "$handoff" || env_error "worker-handoff.json 기록 실패"
  fi
  worker_handoff_valid_file "$handoff" || env_error "worker-handoff.json 이 스키마(schemas/worker-handoff.schema.json)와 다름"
  # 은퇴한 세션(claude 세션 파일 / codex 원장 / native Agent 원장)은 지우지 않고 세대 접미사로 보존한다. 비워 두면 다음 호출이 fresh 로 시작한다(native 는 handoff 검증 뒤 NEW Agent 요청).
  case "$1" in
    claude) record="$WORK_DIR/.session-$FEATURE_WORKER_SESSION";;
    codex) record="$(codex_session_ledger "$FEATURE_WORKER_SESSION")";;
    claude_native) record="$(native_session_ledger "$FEATURE_WORKER_SESSION")";;
    *) env_error "세션 교체: 알 수 없는 워커 종류: $1";;
  esac
  [ ! -f "$record" ] || mv "$record" "$record.gen$old_gen" || env_error "워커 세션 기록 보존 실패: $record"
  jq --argjson gen "$new_gen" --arg fp "$5" --argjson entry "$6" \
    '.generation=$gen | .contract_fingerprint=$fp | .session_id=null | .session_bound=false | if $entry == null then . else .rotations = ((.rotations // []) + [$entry]) end' \
    "$journal" > "$journal.tmp" && mv "$journal.tmp" "$journal" \
    || env_error "worker-session.json 세대 갱신 실패"
}

# ---------- 런타임 재결속 뒤의 세션 교체 ----------
# 재결속은 워커 프롬프트 템플릿을 바꾸므로 옛 버전에서 시작한 세션의 계약 지문이 달라진다. 그 차이만 있을 때는 멈추지 않고 새 세대로 잇는다.
worker_session_rebind_only() { # 저널의 계약 지문 → 0 이면 끝난 재결속의 이전 버전으로 같은 규칙 입력을 다시 계산한 값과 같다. 그 버전이 설치돼 있지 않으면 1
  local rebind old dir
  [ "${FEATURE_LAYOUT:-embedded}" = shared ] || return 1
  for rebind in "$BINDING_REBIND_ROOT"/*/journal.json; do
    [ -f "$rebind" ] || continue
    old="$(jq -r 'select(.steps | index("LOCK_RELEASED") != null) | .bound.runtime_id // empty' "$rebind" 2>/dev/null)" || continue
    dir="$(dirname "$FEATURE_SKILL_DIR")/$old"
    [ -n "$old" ] && [ -d "$dir" ] || continue
    [ "$(SKILL_DIR="$dir" WORKER_SCHEMA="$dir/schemas/worker-result.schema.json" worker_contract_fingerprint 2>/dev/null)" != "$1" ] || return 0
  done
  return 1
}
# unit은 run_worker 직전, 후속 호출은 시작 기록을 쓰기 직전의 경계에서 교체한다.
# 후속 호출의 STARTED/active 기록이 이전 source 증거를 덮기 전에 기존 handoff로 보존한다.
worker_session_rebind_rotate() { # contract_fingerprint
  local journal="$WORK_DIR/worker-session.json" cli last tree gen kind="" ref="" next="${unit_id:-${NATIVE_WORKER_SITE:-}}"
  cli="$(role_cli WORKER)" || env_error "WORKER CLI 라우팅 실패"
  [ "$(role_backend WORKER)" != claude_native ] || cli=claude_native

  gen="$(jq -r '.generation // 1' "$journal")"
  last="$(jq -r '.last_completed_unit_id // "none"' "$journal")"   # 워커가 끝낸 unit 이 아직 없으면 none
  tree="$(snapshot_worktree_tree)" || env_error "작업 트리 스냅샷 실패(재결속 뒤 세션 교체)"
  if [ -z "${unit_id:-}" ]; then
    worker_rebind_followup_source "$next" "$(unit_ids | tail -1)" "$tree"
    kind="$WORKER_FOLLOWUP_KIND"; ref="$WORKER_FOLLOWUP_REF"
  fi
  cp -p "$journal" "$journal.gen$gen" || env_error "worker-session.json 보존 실패"
  worker_session_advance "$cli" "$last" "$next" "$tree" "$1" null "$kind" "$ref"
  _WORKER_REBIND_PENDING=""
  log "Feature Worker 세션 교체: 런타임 재결속으로 워커 프롬프트가 바뀌었다 — generation $((gen + 1)), $next 부터 fresh $cli 세션(계약 문서·context 색인 재주입). 옛 세션 기록은 .gen$gen 으로 보관"
}

# ---------- 이관 시점 뒤 바뀐 작업 트리의 승인 ----------
# 교체된 세대의 첫 호출은 이관 시점 tree 와 지금 작업 트리가 같아야 한다. 그 뒤에 리뷰가 승인한 수정이나 사용자 편집이 쌓이면 원복과 --new 말고는 이어 갈 길이 없다.
# 새 세션에는 아직 대화가 없으므로 이 검사가 막는 것은 '아무도 확인하지 않은 변경'뿐이다. 러너가 바뀐 경로를 보이고, 사용자가 승인한 그 tree 로만 이관 기준을 옮긴다.
# 완료 unit·계약·세션 기록은 바꾸지 않는다. 다른 WORKER_SESSION_MISMATCH(모델·규칙 지문·세션 소실)에는 쓰지 않는다.
worker_handoff_accept_id() { # handoff-tree current-tree → stdout: 이 저널·이관 기록과 두 tree 에만 맞는 값
  { printf 'worker-handoff-accept-v1\0%s\0%s\0' "$1" "$2"; cat "$WORK_DIR/worker-session.json" "$WORK_DIR/worker-handoff.json"; } | sha256_stdin
}
worker_handoff_accept() { # handoff-tree current-tree generation → 0 승인된 tree 로 이관 기준을 옮김 / 1 승인 없음
  local marker="$WORK_DIR/worker-handoff.accept" handoff="$WORK_DIR/worker-handoff.json" journal="$WORK_DIR/worker-session.json" id ts
  [ -f "$marker" ] && [ ! -L "$marker" ] || return 1
  id="$(worker_handoff_accept_id "$1" "$2")" || env_error "이관 tree 승인 값 계산 실패"
  [ "$(cat "$marker")" = "$id" ] || return 1
  ts="$(date '+%Y%m%d-%H%M%S')"
  cp -p "$handoff" "$handoff.before-accept.$ts" || env_error "worker-handoff.json 보존 실패"
  jq --arg id "$id" --arg from "$1" --arg to "$2" --argjson gen "$3" --arg now "$(date '+%FT%T%z')" \
    '.handoff_accepts = ((.handoff_accepts // []) + [{generation:$gen, approval:$id, from_tree:$from, to_tree:$to, recorded_at:$now}])' "$journal" > "$journal.tmp" \
    && jq --arg t "$2" '.source_tree=$t' "$handoff" > "$handoff.tmp" && mv "$journal.tmp" "$journal" && mv "$handoff.tmp" "$handoff" \
    && mv "$marker" "$marker.used.$ts" || env_error "이관 tree 승인 적용 실패"
  log "세션 이관 기준 tree 를 사용자 승인으로 옮겼다(generation $3): $1 → $2 — 이전 기록 $handoff.before-accept.$ts"
}

# unit 완료 직후(run_unit)와 경계 재평가(worker_rotation_boundary_recheck — 세 번째 인자 recheck)에서만 호출된다.
# claude CLI·codex 워커: 판단값은 이 unit 에서 이 실행이 부른 마지막 워커 호출의 usage 행에서
# context_last_turn(마지막 model 호출의 실제 입력 = 컨텍스트 창 점유량; claude stream-json / codex rollout / native Agent 전사의 마지막 본 모델 호출 — 비용 관측이 partial 이어도 따로 검증된 값) 을 먼저 쓴다 — 창 크기(context_window)를
# 알면 비율(WORKER_SESSION_ROTATE_CONTEXT_RATIO), 모르면 고정 임계치. 실측이 없으면 input_per_turn(턴당 평균, 근사)과 고정 임계치를 비교하고 근사 사용을 로그에 남긴다. input_effective 는 invocation 안 모든 turn 의 누적 입력이라 컨텍스트 창 크기가 아니다
# (그걸 쓰면 매 unit 교체된다 — 2026-10-27). 둘 다 없으면 임의 추정 없이 세션을 유지한다. claude 세션 파일·codex 원장 모두 세대 접미사로 은퇴. 마지막 unit 뒤에는 교체하지 않는다(이관할 다음 unit 이 없다).
# native Agent 워커(claude_native): unit·세대·Agent 의 모든 WORKER 호출 행(worker_native_rotation_evidence)의 관측값(context_peak, 없으면 context_last_turn)으로
# 비율(창 크기가 있을 때)·고정 임계치·native 절대 상한(WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS) 중 하나라도 충족한 행이 있으면 교체한다. 관측값이 하나도 없으면 판단 보류(세션 유지).
# 증거는 append-only usage.jsonl 에 남으므로 경계 판단을 다시 해도 같은 결과다. 교체는 저널 세대 갱신과 같은 쓰기로 rotations 에 기록한다.
# followup(세 번째 인자) = 모든 unit 완료 뒤 후속 워커 호출 직전(worker_rotation_followup_boundary): 넷째~여섯째 인자는 site·근거 kind·근거 ref 다.
#   native 증거에 unit 밖(unit_id null) 행을 함께 넣고, claude CLI·codex 는 $WORK_DIR/last-worker-usage-label 의 행을 본다. 다음 unit 대신 site 로 handoff v2 를 쓴다.
maybe_rotate_feature_worker_session() { # completed-unit-id completed-tree [recheck|followup] [site] [evidence-kind] [evidence-ref]
  local mode="${3:-}" site="${4:-}" ev_kind="${5:-}" ev_ref="${6:-}" entry=null ev="" gen="" agent="" cap=""
  local journal="$WORK_DIR/worker-session.json" sid_file="$WORK_DIR/.session-$FEATURE_WORKER_SESSION"
  local threshold="${WORKER_SESSION_ROTATE_INPUT_TOKENS:-0}" observed next="" u old_gen new_gen fp settings_json=""
  local WORKER_ROTATION_COST_DECISION=""   # worker_rotation_cost_gate 가 채운다(동적 범위) — 비용 교체일 때만 값이 있다
  case "$threshold" in ''|*[!0-9]*) env_error "WORKER_SESSION_ROTATE_INPUT_TOKENS 가 정수가 아님: '$threshold'";; esac
  [ "$threshold" -gt 0 ] || return 0
  [ -z "${_WORKER_REBIND_PENDING:-}" ] || return 0   # 재결속으로 더 쓰지 않을 세션이다 — 다음 워커 호출 직전에 worker_session_rebind_rotate 가 교체한다
  local cli ledger nledger; cli="$(role_cli WORKER)" || return 0
  ledger="$(codex_session_ledger "$FEATURE_WORKER_SESSION")"
  # native Agent 워커: 세션 기록은 typed 원장(.session-<key>.native.json)이고 usage 행의 cli 값도 claude_native 다 — 아래 판정·은퇴가 세 번째 종류로 다룬다.
  nledger="$(native_session_ledger "$FEATURE_WORKER_SESSION")"
  [ "$(role_backend WORKER)" != claude_native ] || cli=claude_native
  [ -f "$journal" ] || return 0
  case "$cli" in claude) [ -f "$sid_file" ] || return 0;; codex) [ -f "$ledger" ] || return 0;; claude_native) [ -f "$nledger" ] || return 0;; *) return 0;; esac
  local row basis window ratio="${WORKER_SESSION_ROTATE_CONTEXT_RATIO:-0.8}" hit=0
  if [ "$cli" = claude_native ]; then
    # 판단 시점에도 설정 형식을 확인한다 — native 요청 재실행 pass 는 호출 전 게이트(ensure_feature_worker_session)를 거치지 않고, 환경 변수는 실행마다 달라질 수 있다
    cap="${WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS:-240000}"
    case "$cap" in ''|*[!0-9]*) env_error "WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS 가 정수가 아님: '$cap'";; esac
    case "$ratio" in ''|*[!0-9.]*|.|*.*.*) env_error "WORKER_SESSION_ROTATE_CONTEXT_RATIO 가 소수가 아님: '$ratio'";; esac
    gen="$(jq -r '.generation // 1' "$journal")"; agent="$(jq -r '.agent_id // ""' "$nledger")"
    if [ -n "$agent" ]; then
      ev="$(worker_native_rotation_evidence "$1" "$gen" "$agent" ${site:+include-unitless})" || env_error "세션 교체 판단: usage.jsonl 의 native 워커 증거 요약 실패"
    else
      ev='{"rows":0,"observed":0,"hit":false}'
    fi
    if [ "$(printf '%s' "$ev" | jq -r '.observed')" = 0 ]; then
      [ "$mode" = recheck ] || log "[WARN] 세션 교체 판단 보류 — unit $1 generation $gen 의 native 워커 호출 $(printf '%s' "$ev" | jq -r '.rows')건에서 유효한 컨텍스트 관측이 없다(임의 추정 없이 세션 유지)"
      return 0
    fi
    if [ "$(printf '%s' "$ev" | jq -r '.hit')" = true ]; then
      basis="$(printf '%s' "$ev" | jq -r --arg u "$1" --arg g "$gen" --arg r "$ratio" --arg t "$threshold" --arg c "$cap" '
        "context_peak(호출 안 최대 컨텍스트 — 누적 과금 입력 아님, unit " + $u + " generation " + $g + " 호출 " + (.rows | tostring) + "건) " + (.trigger.tokens | tostring) + "tok ≥ "
        + (.trigger as $tr | [$tr.reasons[] | if . == "ratio" then "비율 " + $r + "(창 " + ($tr.context_window | tostring) + "tok)"
                                               elif . == "fixed_threshold" then "고정 임계치 " + $t + "tok(창 크기 관측 불가 — 비율 미적용)"
                                               else "native 절대 상한 " + $c + "tok" end] | join(" · "))')"
    else
      # 임계치 결과 = 유지. 비용 정책이면 같은 경계에서 비용 비교를 한 번 더 한다 — 교체가 아니면 유지 그대로다
      worker_rotation_cost_gate "${site:-$1}" "$gen" || return 0
      ev="$(printf '%s' "$ev" | jq -c --argjson d "$WORKER_ROTATION_COST_DECISION" \
        '.trigger = {tokens:$d.inputs.C, label:null, reasons:["cost"], context_window:null, context_window_source:null}')" || env_error "세션 교체 판단: 비용 교체 근거 구성 실패"
      basis="$(worker_rotation_cost_basis)"
    fi
    hit=1
  else
    # 이 unit 에서 이 프로세스가 실제로 부른 마지막 워커 호출의 행만 본다 — 재개(워커 미호출)나 label 부재면 이전 unit 값을 재사용하지 않고 유지
    # 후속 경계(followup)는 unit 밖 호출도 남는 마지막 워커 호출 label($WORK_DIR/last-worker-usage-label)을 본다
    local label_file="$WORK_DIR/units/$1/last-usage-label" label=""
    [ "$mode" != followup ] || label_file="$WORK_DIR/last-worker-usage-label"
    [ -f "$label_file" ] && label="$(cat "$label_file")"
    if [ -z "$label" ]; then
      log "세션 교체 판단 보류 — unit $1 에서 이 실행이 부른 워커 호출이 없음(재개 경로). 이전 unit 의 telemetry 는 재사용하지 않는다"
      return 0
    fi
    # 판정 순서:
    #   1) context_last_turn(실측) + context_window 둘 다 있음 → 비율 context_last_turn/context_window ≥ WORKER_SESSION_ROTATE_CONTEXT_RATIO
    #   2) context_last_turn 만 있음(창 크기 관측 불가)      → 고정 임계치 WORKER_SESSION_ROTATE_INPUT_TOKENS 와 비교
    #   3) 실측 없음                                        → input_per_turn(턴당 평균 근사) 과 고정 임계치 비교, 근사 사용을 로그에 남긴다
    #   4) 아무것도 없음                                    → 임의 추정 없이 유지
    local row basis window ratio="${WORKER_SESSION_ROTATE_CONTEXT_RATIO:-0.8}" hit=0
    case "$ratio" in ''|*[!0-9.]*|.|*.*.*) env_error "WORKER_SESSION_ROTATE_CONTEXT_RATIO 가 소수가 아님: '$ratio'";; esac
    row="$(jq -cs --arg l "$label" --arg c "$cli" '[ .[] | select(.role=="WORKER" and .cli==$c and .label==$l) ] | if length==0 then empty else last end' "$WORK_DIR/usage.jsonl" 2>/dev/null || true)"
    observed="$(printf '%s' "$row" | jq -r '.context_last_turn // empty' 2>/dev/null || true)"
    window="$(printf '%s' "$row" | jq -r 'if (.context_window // 0) > 0 then .context_window else empty end' 2>/dev/null || true)"
    if [ -n "$observed" ] && [ -n "$window" ]; then
      basis="context_last_turn/context_window(실측) ${observed}/${window}tok = $(awk -v a="$observed" -v b="$window" 'BEGIN{printf "%.3f", a/b}') ≥ 비율 $ratio"
      [ "$(awk -v a="$observed" -v b="$window" -v r="$ratio" 'BEGIN{print (a/b >= r) ? 1 : 0}')" = 1 ] && hit=1
    elif [ -n "$observed" ]; then
      basis="context_last_turn(실측, 창 크기 관측 불가 → 고정 임계치) ${observed}tok ≥ 임계치 ${threshold}tok"
      [ "$observed" -ge "$threshold" ] && hit=1
    else
      observed="$(printf '%s' "$row" | jq -r '.input_per_turn // empty' 2>/dev/null || true)"
      if [ -z "$observed" ]; then
        log "[WARN] 세션 교체 판단 보류 — usage telemetry 에 호출 $label 의 WORKER context_last_turn/input_per_turn 이 없어 측정 불가(임의 추정 없이 세션 유지)"
        return 0
      fi
      log "세션 교체 판단에 근사값 사용 — 호출 $label 의 실측 context_last_turn 관측 불가, input_per_turn(턴당 평균) ${observed}tok 으로 고정 임계치 ${threshold}tok 와 비교"
      basis="input_per_turn(턴당 평균 근사 — context_last_turn 관측 불가) ${observed}tok ≥ 임계치 ${threshold}tok"
      [ "$observed" -ge "$threshold" ] && hit=1
    fi
  fi
  if [ "$hit" -ne 1 ]; then
    # claude CLI·codex 의 임계치 결과 = 유지. 비용 정책이면 같은 경계에서 비용 비교를 한 번 더 한다
    worker_rotation_cost_gate "${site:-$1}" "$(jq -r '.generation // 1' "$journal")" || return 0
    basis="$(worker_rotation_cost_basis)"
  fi
  if [ "$mode" = followup ]; then next="$site"
  else for u in $(unit_ids); do unit_done_valid "$u" || { next="$u"; break; }; done
  fi
  if [ -z "$next" ]; then
    if [ "$cli" = claude_native ] && [ "$mode" != recheck ]; then
      log "세션 교체 조건 충족($basis) — 다음 unit 이 없어 교체하지 않는다(마지막 unit $1)"
    fi
    [ -z "$WORKER_ROTATION_COST_DECISION" ] || worker_rotation_cost_log "$WORKER_ROTATION_COST_DECISION" keep "rotation_prevented: no next unit"
    return 0
  fi
  if [ "$mode" = recheck ] && [ -z "$2" ]; then
    # 경계 재평가인데 직전 unit 의 완료 시점 tree 가 없다 — 재실행 시점에 잰 tree 를 이관 기준으로 삼으면 중단 뒤의 외부 변경까지 인정된다
    log "[WARN] 세션 교체 경계 재평가: 직전 unit $1 의 교체 조건은 충족($basis)했지만 완료 시점 tree 증거(units/$1/done-tree.json 또는 저널의 완료 기록)가 없다 — 자동 교체하지 않고 세션을 유지한다"
    [ -z "$WORKER_ROTATION_COST_DECISION" ] || worker_rotation_cost_log "$WORKER_ROTATION_COST_DECISION" keep "rotation_prevented: missing done tree"
    return 0
  fi
  # native: 원장을 은퇴시키기 전에(첫 쓰기 전) 요청 발행과 같은 원장 검사를 한다 — 정상 완료 경계는 대개 native 요청 재실행 pass 라
  # unit 시작의 세션 전제 확인을 거치지 않았고, 경계 재평가도 같은 게이트를 지난다. 불일치는 원장·저널 세대·handoff 를 바꾸지 않고 WORKER_SESSION_MISMATCH.
  [ "$cli" != claude_native ] || worker_native_ledger_gate "세션 교체(unit $1 완료 → unit $next)"
  [ "$mode" != recheck ] || log "세션 교체 경계 재평가: unit $next 시작 전 직전 unit $1 의 증거로 교체한다(source tree $2)"
  old_gen="$(jq -r '.generation // 1' "$journal")"; new_gen=$((old_gen + 1))
  settings_json="$(rotate_settings_source_json)"
  if [ "$cli" = claude_native ]; then
    # 교체 기록(저널 rotations 항목) — 아래 저널 세대 갱신과 같은 쓰기로 붙는다. claude CLI·codex 는 entry 가 null 이라 저널 결과가 기존과 같다
    entry="$(printf '%s' "$ev" | jq -c --argjson from "$old_gen" --argjson to "$new_gen" --arg last "$1" --arg next "$next" --arg a "$agent" \
      --argjson t "$threshold" --arg r "$ratio" --argjson c "$cap" --arg now "$(date '+%FT%T%z')" --arg mode "$mode" \
      --argjson src "${settings_json:-null}" --argjson cost "${WORKER_ROTATION_COST_DECISION:-null}" '
      {from_generation:$from, to_generation:$to, last_completed_unit:$last, next_unit:$next, agent_id:$a, reasons:.trigger.reasons,
       boundary:(if $mode == "followup" then "followup" else "unit" end)}
      + (if $mode == "followup" then {next_site:$next} else {} end)
      + (if $cost == null then {} else {cost_decision:$cost} end)
      + {thresholds:{rotate_input_tokens:$t, context_ratio:($r | tonumber), native_max_context_tokens:$c}, thresholds_source:$src,
       observed:{context_peak:.peak.tokens, context_peak_label:.peak.label, context_last_turn:.last.context_last_turn,
                 context_window:.trigger.context_window, context_window_source:.trigger.context_window_source,
                 compactions:.compactions, compaction_pre_tokens:.compaction_pre_tokens},
       recorded_at:$now}')" || env_error "세션 교체 기록(rotations) 구성 실패"
  fi
  fp="$(jq -r '.contract_fingerprint' "$journal")"
  if [ "$mode" = followup ]; then worker_session_advance "$cli" "$1" "$site" "$2" "$fp" "$entry" "$ev_kind" "$ev_ref"
  else worker_session_advance "$cli" "$1" "$next" "$2" "$fp" "$entry"
  fi
  [ -z "$WORKER_ROTATION_COST_DECISION" ] || worker_rotation_cost_log "$WORKER_ROTATION_COST_DECISION" rotate
  local from_where="unit $next 부터" settings_note=""
  [ "$mode" != followup ] || from_where="$next 부터"
  if [ -n "$settings_json" ]; then
    settings_note="$(printf '%s' "$settings_json" | jq -r '
      " [설정 " + ([.settings | to_entries[] | select(.value.value != null) | "\(.key)=\(.value.value)(\(.value.source))"] | join(" ")) + ", config \(.config_file)]"' 2>/dev/null)" || settings_note=""
  fi
  log "Feature Worker 세션 교체 예약: $basis — generation $new_gen, $from_where fresh $cli 세션(계약 문서·context 색인 재주입)$settings_note"
}

# ---------- 비용 기반 교체(WORKER_SESSION_ROTATE_POLICY=cost) — 모델·LLM 호출 없음 ----------
# 정책 설정 형식 검사: 워커 호출 전 게이트(ensure_feature_worker_session)와 판단 시점(native 재실행 pass 는 호출 전 게이트를 거치지 않는다)에서 부른다.
worker_rotation_policy_check() {
  case "${WORKER_SESSION_ROTATE_POLICY:-threshold}" in threshold|cost) ;; *) env_error "WORKER_SESSION_ROTATE_POLICY 는 threshold 또는 cost 여야 한다: '${WORKER_SESSION_ROTATE_POLICY}'";; esac
  case "${WORKER_SESSION_ROTATE_COST_MARGIN:-0.5}" in ''|*[!0-9.]*|.|*.*.*) env_error "WORKER_SESSION_ROTATE_COST_MARGIN 가 0 이상의 소수가 아님: '${WORKER_SESSION_ROTATE_COST_MARGIN}'";; esac
  case "${WORKER_SESSION_ROTATE_MIN_CALLS:-3}" in ''|*[!0-9]*) env_error "WORKER_SESSION_ROTATE_MIN_CALLS 가 0 이상의 정수가 아님: '${WORKER_SESSION_ROTATE_MIN_CALLS}'";; esac
}
# worker_rotation_cost_decision <unit-or-site> <generation> → stdout JSON {rotate, reason, inputs, ranges, assumptions, keep_estimate, rotate_estimate}
#   usage.jsonl 의 native WORKER 행(usage_dedup, 거부 실행 exit 43 제외, worker_generation 이 있는 행)만 읽는다. 파일을 쓰지 않는다.
#   C       = 이 세대의 마지막 context_last_turn
#   F       = 세대마다 첫 행의 context_first_turn(첫 요청 컨텍스트) — 현재 세대 포함 범위
#   E       = 세대마다 첫 완료 unit 의 마지막 행 context_last_turn − 그 세대의 F(그 unit 자체 작업도 재탐색으로 센다 — 유지 쪽으로만 치우친다)
#   R       = 남은 unit 수 × 완료 unit 당 워커 호출 수(최소·최대)
#   p_read  = 관측 모델의 가격표 cache_read, p_write = 이 세대 추정 행들의 캐시 쓰기 실효 단가(추정 비용에서 입력·캐시 읽기·출력 몫을 뺀 값 ÷ 캐시 쓰기 토큰 —
#             훅이 5분/1시간 분할로 추정한 값이므로 관측한 분할의 가중 단가와 같다). 단가는 USD / 1M tokens.
#   교체 = 빠진 값이 없고, 이 세대 호출 ≥ WORKER_SESSION_ROTATE_MIN_CALLS 이고, R_min × (C − F_max − E_max) × p_read > (F_max + E_max) × (p_write − p_read) × (1 + 여유).
worker_rotation_cost_decision() {
  local f="$WORK_DIR/usage.jsonl" u done_units='[]' remaining=0 model price='null'
  for u in $(unit_ids); do
    if unit_done_valid "$u"; then done_units="$(jq -c --arg u "$u" '. + [$u]' <<< "$done_units")" || return 1
    else remaining=$((remaining + 1)); fi
  done
  model="$( { [ ! -f "$f" ] || jq -R 'fromjson? | objects' "$f"; } \
    | jq -rs --argjson g "$2" '[.[] | select(.role=="WORKER" and .backend=="claude_native" and .worker_generation==$g) | .model | strings] | last // ""')" || return 1
  [ -z "$model" ] || price="$(claude_model_pricing "$model")" || price='null'
  price="$(jq -c 'if .kind == "flat" then . else null end' <<< "$price")" || return 1
  { [ ! -f "$f" ] || jq -R 'fromjson? | objects' "$f"; } | jq -cs --arg at "$1" --argjson g "$2" --argjson done "$done_units" --argjson rem "$remaining" \
    --argjson p "$price" --arg model "$model" --arg margin "${WORKER_SESSION_ROTATE_COST_MARGIN:-0.5}" --arg min_calls "${WORKER_SESSION_ROTATE_MIN_CALLS:-3}" \
    --arg basis "${CLAUDE_PRICING_BASIS:-}" "$USAGE_JQ_DEFS"'
    def rng: if length == 0 then null else {min: min, max: max} end;
    # Detailed rows report Advisor money in estimated_cost_usd, not in the main token counters.
    # Do not infer a write rate from partial or mixed-model main totals. Old rows are main-only.
    def rotation_price($model):
      if .usage_breakdown == null then .estimated_cost_usd
      else .usage_breakdown as $b
        | if $b.main_pricing_complete == true and $b.main_priced_model == $model
          then $b.main_estimated_cost_usd else null end
      end;
    ($margin | tonumber) as $m | ($min_calls | tonumber) as $mc |
    (usage_dedup | map(select(.role == "WORKER" and .backend == "claude_native" and (.exit_code // 0) != 43 and (.worker_generation | type) == "number"))) as $w
    | ($w | map(select(.worker_generation == $g))) as $cur
    | ([$cur[] | .context_last_turn | numbers] | last) as $C
    | ($w | group_by(.worker_generation)) as $gens
    | [$gens[] | .[0].context_first_turn | numbers] as $Fs
    | [$gens[] | . as $rows | (.[0].context_first_turn | numbers) as $f
        | ([$rows[] | .unit_id | select(. as $x | $done | any(. == $x))] | first) as $u1 | select($u1 != null)
        | ([$rows[] | select(.unit_id == $u1) | .context_last_turn | numbers] | last) as $l | select($l != null)
        | $l - $f] as $Es
    | [$done[] as $d | [$w[] | select(.unit_id == $d)] | length | select(. > 0)] as $calls
    | (if ($calls | length) == 0 then null else {min: ($rem * ($calls | min)), max: ($rem * ($calls | max))} end) as $R
    | [$cur[] | select(.model == $model) | . + {rotation_cost:rotation_price($model)}
        | select((.rotation_cost | type) == "number" and (.cache_write | type) == "number" and .cache_write > 0
                       and (.input_uncached | type) == "number" and (.cache_read | type) == "number" and (.output | type) == "number")] as $sp
    | (if $p == null or ($sp | length) == 0 then null
       else (($sp | map(.rotation_cost * 1000000 - .input_uncached * $p.input - .cache_read * $p.cache_read - .output * $p.output) | add)
             / ($sp | map(.cache_write) | add)) end) as $pw
    | ($Fs | rng) as $F | ($Es | rng) as $E | ($cur | length) as $n
    | [if $p == null then "price" else empty end, if $pw == null then "split" else empty end, if $F == null then "F" else empty end,
       if $E == null then "E" else empty end, if $R == null then "R" else empty end, if $C == null then "C" else empty end] as $missing
    | (if ($missing | length) > 0 then null else $R.min * ($C - $F.max - $E.max) * $p.cache_read / 1000000 end) as $keep
    | (if ($missing | length) > 0 then null else ($F.max + $E.max) * ($pw - $p.cache_read) * (1 + $m) / 1000000 end) as $rot
    | {rotate: (($missing | length) == 0 and $n >= $mc and $keep > $rot),
       reason: (if ($missing | length) > 0 then "missing(" + ($missing | join(",")) + ") — 임계치 결과(유지)를 그대로 둔다"
                elif $n < $mc then "too_few_calls — 세대 \($g) 의 워커 호출 \($n)건 < WORKER_SESSION_ROTATE_MIN_CALLS \($mc)"
                elif $keep > $rot then "cost — 유지 예상 비용이 새 세션 예상 비용(여유 포함)보다 크다"
                else "keep — 새 세션 예상 비용(여유 포함)이 유지 예상 비용 이상이다" end),
       inputs: {at: $at, generation: $g, model: (if $model == "" then null else $model end), C: $C, remaining_units: $rem, completed_units: ($done | length),
                calls_in_generation: $n, p_read: $p.cache_read, p_write: $pw, margin: $m, min_calls: $mc,
                pricing_basis: (if $p == null then null else $basis end), missing: $missing},
       ranges: {F: $F, E: $E, R: $R, calls_per_completed_unit: ($calls | rng)},
       assumptions: ["새 세션 비용은 상한(F_max + E_max)의 캐시 쓰기, 남은 호출은 하한(R_min)으로 잡는다 — 단일 점추정이 아니라 교체를 어렵게 하는 쪽",
                     "E 는 첫 완료 unit 의 자체 작업까지 재탐색으로 센다(유지 쪽으로만 치우친다)",
                     "단가는 API 표준 요금 환산(USD / 1M tokens) — 구독 청구액 아님",
                     "추정치는 관측값으로 계산한 예상이며 실제 다음 세대 비용은 보고서의 worker_generation 별 비용으로 확인한다"],
       keep_estimate: $keep, rotate_estimate: $rot}'
}
# 비용 정책의 경계 판단 한 번: 정책이 cost 일 때만 판단한다. 경계마다 <WORK_DIR>/worker-rotation-decisions.jsonl 에 실제 결과로 한 줄 남긴다 —
# 유지는 여기서, 교체 판단은 호출자가 세대를 실제로 올린 뒤 rotate 로, 뒤 검사(다음 unit 없음·완료 tree 없음·원장 게이트)가 막으면 그 사유의 keep 으로 쓴다.
# 반환 0 = 교체(WORKER_ROTATION_COST_DECISION 에 판단 JSON — 호출자의 동적 범위 변수) / 1 = 유지(정책 threshold 포함).
worker_rotation_cost_gate() { # unit-or-site generation
  local d
  worker_rotation_policy_check
  [ "${WORKER_SESSION_ROTATE_POLICY:-threshold}" = cost ] || return 1
  d="$(worker_rotation_cost_decision "$1" "$2")" && [ -n "$d" ] || env_error "세션 교체 비용 판단 실패(usage.jsonl·가격표 읽기)"
  if [ "$(jq -r '.rotate' <<< "$d")" = true ]; then WORKER_ROTATION_COST_DECISION="$d"; return 0; fi
  worker_rotation_cost_log "$d" keep
  log "비용 기반 세션 교체 판단: 유지 — $(jq -r '.reason' <<< "$d") (기록 $WORK_DIR/worker-rotation-decisions.jsonl)"
  return 1
}
# 비용 판단 한 줄 기록: outcome 은 실제 결과(rotate·keep). 셋째 인자(막힌 사유)가 있으면 reason 을 그 사유로 두고 판단 당시 사유는 decision_reason 으로 남긴다.
worker_rotation_cost_log() { # decision-json outcome [prevented-reason]
  jq -c --arg now "$(date '+%FT%T%z')" --arg o "$2" --arg why "${3:-}" \
    '{policy: "cost", policy_reason: "WORKER_SESSION_ROTATE_POLICY=cost — 임계치 규칙의 결과가 유지인 경계", outcome: $o, recorded_at: $now} + .
     + (if $why == "" then {} else {reason: $why, decision_reason: .reason} end)' \
    <<< "$1" >> "$WORK_DIR/worker-rotation-decisions.jsonl" || env_error "worker-rotation-decisions.jsonl 기록 실패"
}
worker_rotation_cost_basis() { # 교체 로그 문구
  jq -r '"비용 비교(WORKER_SESSION_ROTATE_POLICY=cost, generation \(.inputs.generation)) — 유지 예상 $\(.keep_estimate) > 새 세션 예상 $\(.rotate_estimate)(여유 \(.inputs.margin) 포함, C \(.inputs.C)tok · F \(.ranges.F.min)-\(.ranges.F.max) · E \(.ranges.E.min)-\(.ranges.E.max) · R \(.ranges.R.min)-\(.ranges.R.max))"' \
    <<< "$WORKER_ROTATION_COST_DECISION"
}

# native 워커 원장 게이트(모델 0회·읽기 전용): 요청 발행(native_session_begin)과 같은 원장 검사(native_session_ledger_check)를 Feature Worker 세션 전제 확인과
# 세션 교체(원장 은퇴) 직전에 돌린다. agent 정의 해시는 파일을 쓰지 않고 native_definition_ensure 와 같은 판정(native_definition_expected)으로 구한다.
# 불일치는 WORKER_SESSION_MISMATCH 다 — 원장·저널·handoff 를 바꾸기 전에 멈추고 새 Agent 요청을 내지 않는다. 원장이 있을 때만 부른다.
worker_native_ledger_gate() { # 맥락 문구
  local model effort msg
  model="$(role_model WORKER)" || env_error "WORKER 모델 라우팅 실패"
  effort="$(role_effort WORKER)" || env_error "WORKER effort 라우팅 실패"
  native_definition_expected WORKER "$model" "$effort" || env_error "$1: native 워커 agent 정의 해시 계산 실패"
  if ! msg="$(native_session_ledger_check WORKER "$FEATURE_WORKER_SESSION" "$model" "$effort" "$NATIVE_DEF_EXPECTED_SHA" 2>&1)"; then
    [ -z "${WORKER_ROTATION_COST_DECISION:-}" ] || worker_rotation_cost_log "$WORKER_ROTATION_COST_DECISION" keep "rotation_prevented: ledger gate"
    stop_need_user WORKER_SESSION_MISMATCH "$1: Feature Worker native Agent 원장($(native_session_ledger "$FEATURE_WORKER_SESSION"))이 현재 세션 전제와 다르다 — ${msg} — 원장·저널·handoff 를 바꾸지 않았고 묵시적 fresh Agent 를 만들지 않는다. 원래 설정·메인 세션으로 되돌려 재실행하거나, 사용자가 재시작 방식(--new 등)을 명시하라"
  fi
}

# native 워커 교체 증거 요약(모델·파일 쓰기 없음): usage.jsonl 의 행 중 role WORKER·backend claude_native·unit_id·worker_generation·agent_id 가 모두 일치하는 것(E).
# 줄 단위로 읽어 JSON 객체인 줄만 쓴다 — 읽을 수 없는 줄 하나 때문에 증거 전체를 버리지 않는다. 파일이 없으면 행 0.
# 행의 관측값 O = context_peak(숫자), 없으면 context_last_turn(숫자). 충족 사유: 창 크기(context_window > 0)가 있으면 O/창 ≥ 비율 → ratio, 없으면 O ≥ 고정 임계치 → fixed_threshold,
# 그리고 절대 상한 > 0 이고 O ≥ 상한 → native_absolute_cap. 임계치·비율·상한은 호출자(maybe_rotate_feature_worker_session)가 검증한 설정 값이다.
# 넷째 인자(include-unitless)가 있으면 unit_id 가 null 인 행(unit 밖 워커 호출)도 대상이다 — 후속 경계 판단용.
worker_native_rotation_evidence() { # unit-id generation agent-id [include-unitless]  → stdout JSON 한 줄
  local f="$WORK_DIR/usage.jsonl"
  if [ -f "$f" ]; then jq -R 'fromjson? | objects' "$f"; fi \
    | jq -cs --arg u "$1" --argjson g "$2" --arg a "$3" --arg t "${WORKER_SESSION_ROTATE_INPUT_TOKENS:-0}" \
        --arg r "${WORKER_SESSION_ROTATE_CONTEXT_RATIO:-0.8}" --arg c "${WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS:-240000}" --arg nu "${4:-}" '
      [.[] | select(.role=="WORKER" and .backend=="claude_native" and (.unit_id==$u or ($nu != "" and .unit_id==null))
                    and .worker_generation==$g and .agent_id==$a and (.exit_code // 0) != 43)] as $e
      | [$e[] | {label, w:.context_window, ws:.context_window_source,
                 o:(if (.context_peak|type)=="number" then .context_peak elif (.context_last_turn|type)=="number" then .context_last_turn else null end)}
             | select(.o != null)
             | . + {reasons:((if (.w|type)=="number" and .w > 0 then (if .o / .w >= ($r|tonumber) then ["ratio"] else [] end)
                             elif .o >= ($t|tonumber) then ["fixed_threshold"] else [] end)
                            + (if ($c|tonumber) > 0 and .o >= ($c|tonumber) then ["native_absolute_cap"] else [] end))}] as $obs
      | ([$obs[] | select(.reasons|length > 0)]) as $hits
      | {rows:($e|length), observed:($obs|length), hit:(($hits|length) > 0),
         trigger:(if ($hits|length) == 0 then null else ($hits | max_by(.o)
                  | {tokens:.o, label, reasons, context_window:(if (.w|type)=="number" and .w > 0 then .w else null end), context_window_source:.ws}) end),
         peak:(if ($obs|length) == 0 then null else ($obs | max_by(.o) | {tokens:.o, label}) end),
         last:(if ($e|length) == 0 then null else ($e | last | {context_last_turn, label}) end),
         compactions:([$e[].context_compactions | numbers] | if length == 0 then null else add end),
         compaction_pre_tokens:([$e[].compaction_pre_tokens | numbers] | max)}'
}

# 경계 재평가(모델 0회): native 워커의 unit N 시작 때(요청 재실행 pass 가 아닐 때) 직전 unit P 의 경계 판단이 빠졌을 수 있으면
# (done.json 뒤 저널 갱신·경계 판단 전에 중단) P 에 대해 같은 판단을 다시 한다. P 는 unit 순서의 바로 앞 unit 이다(저널 기록으로 정하지 않는다).
# 호출자 계약(run_unit): 먼저 ensure_feature_worker_session 이 기존 세션 전제(계약 지문·저널↔원장 불변식·부모 세션 결속)를 통과한 뒤에만 부른다 — 검증 전에 원장·저널을 바꾸지 않는다.
# 호출자는 이 함수를 조건식이 아닌 일반 문장으로 부르고(조건식 안이면 set -e 가 호출 트리 전체에서 꺼진다), 뒤이어 ensure_feature_worker_session 을 다시 불러
# 교체했으면 새 세대의 handoff(스키마·계약 지문·현재 tree)를 검증한다. 교체 여부와 무관하게 항상 0 이다(중단은 env_error·stop_need_user).
# 조건: 저널 결속·native 원장 있음, P 의 완료 체크포인트 유효, 이 세션이 N 에서 아직 쓰이지 않음(N 의 증거 행 0). 하나라도 아니면 아무것도 하지 않는다.
# source tree 는 P 의 완료 시점에 기록된 것만 쓴다: P 의 done.json 에 묶인 완료 tree 증거(units/P/done-tree.json), 없으면 저널의 완료 기록이 P 일 때 그 tree(증거 파일 이전의 체크포인트).
# 둘 다 없으면 교체하지 않는다(세션 유지). 재평가 시점의 작업 트리나 units/N/before.tree(재실행 때 처음 잴 수 있다)는 쓰지 않는다. 저널의 완료 기록은 고치지 않는다.
worker_rotation_boundary_recheck() { # unit-id
  local n="$1" journal="$WORK_DIR/worker-session.json" nledger prev="" u gen agent ev src
  [ "$(role_backend WORKER)" = claude_native ] || return 0
  [ -f "$journal" ] && [ "$(jq -r '.session_bound // false' "$journal")" = true ] || return 0
  nledger="$(native_session_ledger "$FEATURE_WORKER_SESSION")"
  [ -f "$nledger" ] || return 0
  for u in $(unit_ids); do
    [ "$u" != "$n" ] || break
    prev="$u"
  done
  [ -n "$prev" ] || return 0
  unit_done_valid "$prev" || return 0
  gen="$(jq -r '.generation // 1' "$journal")"; agent="$(jq -r '.agent_id // ""' "$nledger")"
  ev="$(worker_native_rotation_evidence "$n" "$gen" "$agent")" || return 0
  [ "$(printf '%s' "$ev" | jq -r '.rows')" = 0 ] || return 0
  src="$(worker_unit_done_tree "$prev")" || src=""
  if [ -z "$src" ] && [ "$(jq -r '.last_completed_unit_id // ""' "$journal")" = "$prev" ]; then
    src="$(jq -r '.last_completed_tree // ""' "$journal")"
  fi
  maybe_rotate_feature_worker_session "$prev" "$src" recheck
}

# Reused checkpoints may sit between two actual recovery turns. At the
# actual call site use the last recovered worker's checked tree, not the
# historic tree of the immediately preceding no-worker unit.
worker_rotation_recovery_boundary() { # next unit
  local next="$1" journal="$WORK_DIR/worker-session.json" last cur src
  [ -f "$journal" ] || return 0
  last="$(jq -r '.last_completed_unit_id // ""' "$journal")" || return 0
  [ -n "$last" ] && [ "$last" != "$next" ] || return 0
  unit_done_valid "$last" && chain_recovery_attempt_phase "$last" attempt.ready || return 0
  src="$(worker_unit_done_tree "$last")" && cur="$(snapshot_worktree_tree)" || return 0
  [ "$src" = "$cur" ] && [ "$src" = "$(chain_recovery_progress_tree)" ] || return 0
  maybe_rotate_feature_worker_session "$last" "$src" recheck
}

# The same source proof is used by telemetry rotations and forced runtime
# rebind rotations. A current snapshot alone is never an approval receipt.
# Output variables: WORKER_FOLLOWUP_KIND, WORKER_FOLLOWUP_REF, WORKER_FOLLOWUP_DETAIL.
worker_followup_source() { # site last-unit current-tree → 0 proven / 1 unavailable
  local site="$1" last="$2" cur="$3" d f
  WORKER_FOLLOWUP_KIND=""; WORKER_FOLLOWUP_REF=""; WORKER_FOLLOWUP_DETAIL=""
  case "$site" in
    verify-fix)
      if verify_approved_fingerprint >/dev/null 2>&1; then WORKER_FOLLOWUP_KIND=approval; WORKER_FOLLOWUP_REF="$WORK_DIR/approved.fingerprint"
      else WORKER_FOLLOWUP_DETAIL="승인 지문 불일치"; fi;;
    review-gap)
      if jq -e 'has("worker_run")' "$DOC_GAP_RESUME" >/dev/null 2>&1; then WORKER_FOLLOWUP_DETAIL="이 gap 의 이전 워커 실행 기록 있음"
      elif [ "$cur" = "$(doc_gap_field '.source_tree')" ]; then WORKER_FOLLOWUP_KIND=doc_gap; WORKER_FOLLOWUP_REF="$DOC_GAP_RESUME"
      else WORKER_FOLLOWUP_DETAIL="doc-gap source tree 불일치"; fi;;
    check-fix)
      if [ "$(worker_unit_done_tree "$last" 2>/dev/null)" = "$cur" ]; then
        WORKER_FOLLOWUP_KIND=unit_done; WORKER_FOLLOWUP_REF="$WORK_DIR/units/$last/done-tree.json"
      fi
      if [ -z "$WORKER_FOLLOWUP_KIND" ]; then
        d="$(ls -d "$WORK_DIR"/reviews/impl-attempt-*/ 2>/dev/null | sort | tail -1)" || d=""   # 후보가 없으면 ls 실패(pipefail) — 빈 값
        f="$([ -z "$d" ] || ls "$d"fixer-after-round-*.tree 2>/dev/null | sort | tail -1)" || f=""
        if [ -n "$f" ] && [ "$(cat "$f")" = "$cur" ]; then WORKER_FOLLOWUP_KIND=fixer_round; WORKER_FOLLOWUP_REF="$f"; fi
      fi
      if [ -z "$WORKER_FOLLOWUP_KIND" ] && [ -f "$CHECK_FIX_PENDING" ] && jq -e '.active == false and .outcome == "DONE"' "$CHECK_FIX_PENDING" >/dev/null 2>&1; then
        f="$WORK_DIR/$(jq -r '.tag' "$CHECK_FIX_PENDING")-after.tree"
        if [ -f "$f" ] && [ "$(cat "$f")" = "$cur" ]; then WORKER_FOLLOWUP_KIND=check_fix; WORKER_FOLLOWUP_REF="$f"; fi
      fi
      if [ -z "$WORKER_FOLLOWUP_KIND" ] && [ -f "$DOC_GAP_RESUME" ] && [ "$(doc_gap_field '.worker_run.state // ""')" = DONE ] \
        && [ "$(doc_gap_field '.worker_run.after_tree // ""')" = "$cur" ]; then
        WORKER_FOLLOWUP_KIND=review_gap; WORKER_FOLLOWUP_REF="$DOC_GAP_RESUME"
      fi
      [ -n "$WORKER_FOLLOWUP_KIND" ] || WORKER_FOLLOWUP_DETAIL="결속된 tree 없음";;
  esac
  [ -n "$WORKER_FOLLOWUP_KIND" ]
}

worker_rebind_followup_source() { # site last-unit current-tree — stop before retiring the old ledger
  worker_followup_source "$1" "$2" "$3" ||
    stop_need_user WORKER_SESSION_MISMATCH "재결속 뒤 후속 세션 교체를 보류한다($1): ${WORKER_FOLLOWUP_DETAIL:-결속된 tree 없음}. 현재 tree를 승인 근거로 쓰지 않고 기존 세션을 보존한다. 근거와 작업 트리를 확인한 뒤 같은 명령으로 재개한다"
}

# 후속 경계 판단(모델 0회): 모든 unit 완료 뒤 후속 워커 호출(verify-fix·check-fix·review-gap) 직전에 교체 임계치를 다시 본다.
# 호출자 계약(feature-run.sh): ensure_feature_worker_session 통과 뒤 일반 문장으로 부른다(조건식 안이면 set -e 가 꺼진다). native 재실행 pass 분기에서는 부르지 않는다.
# source tree 는 그 지점의 기존 게이트가 결속한 tree 만 쓴다 — 지금 잰 tree 는 결속 근거와 같을 때만 인정한다. 조건이 하나라도 아니면 사유를 남기고 세션을 유지한다.
# 판단·은퇴·기록은 maybe_rotate_feature_worker_session(followup 모드)이 한다. 항상 0 이다(중단은 env_error·stop_need_user).
worker_rotation_followup_boundary() { # site
  local site="$1" journal="$WORK_DIR/worker-session.json" threshold="${WORKER_SESSION_ROTATE_INPUT_TOKENS:-0}"
  local u last="" why="" backend record cur="" src="" kind="" ref=""
  if [ -n "${_WORKER_REBIND_PENDING:-}" ]; then
    local unit_id="" fp
    fp="$(worker_contract_fingerprint)" || env_error "워커 계약 지문 계산 실패(재결속 후속 경계)"
    NATIVE_WORKER_SITE="$site" worker_session_rebind_rotate "$fp"
    worker_handoff_gate_for_fresh "$journal" "$fp"
    return 0
  fi
  case "$threshold" in ''|*[!0-9]*) env_error "WORKER_SESSION_ROTATE_INPUT_TOKENS 가 정수가 아님: '$threshold'";; esac
  [ "$threshold" -gt 0 ] || return 0
  for u in $(unit_ids); do
    unit_done_valid "$u" || { why="완료되지 않은 unit($u)"; break; }
    last="$u"
  done
  if [ -z "$why" ]; then
    backend="$(role_backend WORKER)" || env_error "WORKER backend 라우팅 실패"
    case "$backend" in
      claude_native) record="$(native_session_ledger "$FEATURE_WORKER_SESSION")";;
      claude_cli) record="$WORK_DIR/.session-$FEATURE_WORKER_SESSION";;
      *) record="$(codex_session_ledger "$FEATURE_WORKER_SESSION")";;
    esac
    if [ -z "$last" ] || [ ! -f "$journal" ] || [ "$(jq -r '.session_bound // false' "$journal")" != true ] || [ ! -f "$record" ]; then why="결속된 세션 없음"
    elif native_pending_present; then why="진행 중 native 요청"
    elif { [ -f "$WORKER_OUTCOME_GUARD" ] && jq -e '.active == true' "$WORKER_OUTCOME_GUARD" >/dev/null 2>&1; } \
      || { [ -f "$BASELINE_GUARD" ] && jq -e '.active == true' "$BASELINE_GUARD" >/dev/null 2>&1; } \
      || { [ -f "$WORK_DIR/units/$last/resolved-gap-repeated.json" ] && jq -e '.active == true' "$WORK_DIR/units/$last/resolved-gap-repeated.json" >/dev/null 2>&1; }; then
      why="가드 활성"
    elif [ -f "$DOC_GAP_RESUME" ] && [ "$(doc_gap_next_step)" = WAITING_USER ]; then why="사용자 대기 중"
    fi
  fi
  if [ -z "$why" ]; then
    cur="$(snapshot_worktree_tree)" || env_error "작업 트리 스냅샷 실패(후속 경계 교체 판단)"
    if worker_followup_source "$site" "$last" "$cur"; then
      src="$cur"; kind="$WORKER_FOLLOWUP_KIND"; ref="$WORKER_FOLLOWUP_REF"
    else why="${WORKER_FOLLOWUP_DETAIL:-결속된 tree 없음}"; fi
  fi
  if [ -n "$why" ]; then
    log "후속 경계($site) 세션 교체 판단 보류 — $why"
    return 0
  fi
  if [ -d "$WORK_DIR/recovery/approved" ]; then
    local actual recovery
    actual="$(jq -r '.last_completed_unit_id // ""' "$journal")" || actual=""
    if [[ "$actual" =~ ^[0-9]+-[a-z0-9][a-z0-9-]*$ ]] && [ "$actual" != "$last" ] &&
       unit_done_valid "$actual"; then
      recovery="$(jq -r '.recovery_id // ""' "$WORK_DIR/units/$actual/done.json")"
      if [[ "$recovery" =~ ^[0-9a-f]{64}$ ]] && [ -f "$WORK_DIR/recovery/approved/$recovery/finished" ]; then
        last="$actual"  # telemetry only; source and review/gap evidence stay bound above
      fi
    fi
  fi
  maybe_rotate_feature_worker_session "$last" "$src" followup "$site" "$kind" "$ref"
  return 0
}

# 워커 호출 전 세션 전제 확정(모델 호출 0회). 호출자 계약: stop_need_user / env_error / log 가 정의돼 있다.
#   저널 없음 + 이전 체계(unit 별 fresh 세션)의 흔적 또는 완료 unit 체크포인트 → 묵시적 마이그레이션 금지, 사용자에게.
#     이어 돌리기로 결정했으면 $WORK_DIR/worker-session.migrate 파일을 만들고 재실행(마커는 1회 소비되고 새 세션 저널이 생긴다).
#   저널 있음 + cli·모델·effort·계약 지문·세션 ID 불일치 → 자동 resume 금지, 자동 fresh 재생성 금지, 사용자에게.
#     예외는 끝난 런타임 재결속만으로 달라진 계약 지문 하나다(worker_session_rebind_only) — unit 호출 또는 후속 시작 기록 직전 경계에서 옛 기록을 보관하고 새 세대로 넘긴다.
# 세션 증거가 없는 상태에서 fresh 세션을 만들어도 되는지 — generation 1 이면 '아직 미생성'이라 통과, 교체된 세대면 그 세대의
# worker-handoff.json 이 스키마·계약 지문·현재 tree 와 일치해야만 통과한다(claude·codex 공용). 불일치는 모델 호출 0회로 멈춘다.
worker_handoff_gate_for_fresh() { # journal contract_fingerprint
  local journal="$1" fp="$2" gen; gen="$(jq -r '.generation // 1' "$journal")"
  if [ -f "$WORK_DIR/worker-handoff.json" ] && [ "$(jq -r '.generation' "$WORK_DIR/worker-handoff.json" 2>/dev/null)" = "$gen" ]; then
    # 세션 교체 직후의 fresh 세대 — 이관 정보(worker-handoff.json)가 스키마·계약 지문·현재 tree 와 일치해야만 새 세션을 만든다
    worker_handoff_valid_file "$WORK_DIR/worker-handoff.json" \
      || stop_need_user WORKER_SESSION_MISMATCH "worker-handoff.json 이 스키마(schemas/worker-handoff.schema.json)와 다르다 — 이관 정보를 신뢰할 수 없으므로 fresh 세션을 만들지 않는다. 체크포인트를 손으로 고치지 말고, --new 또는 사용자 정리 후 재실행"
    [ "$(jq -r '.contract_fingerprint' "$WORK_DIR/worker-handoff.json")" = "$fp" ] \
      || stop_need_user WORKER_SESSION_MISMATCH "worker-handoff.json 의 계약 지문이 현재 워커 규칙·프롬프트와 다르다 — 이관 시점과 계약이 달라졌으므로 자동으로 fresh 세션을 만들지 않는다. 규칙을 교체 시점으로 되돌리거나 --new"
    local handoff_tree cur_tree
    handoff_tree="$(jq -r '.source_tree' "$WORK_DIR/worker-handoff.json")"
    cur_tree="$(snapshot_worktree_tree)" || env_error "작업 트리 스냅샷 실패"
    # 저장소에 없는 tree 는 무엇이 바뀌었는지 보여 줄 수 없다 — 승인 값도 내지 않는다
    [ "$handoff_tree" = "$cur_tree" ] || git cat-file -e "$handoff_tree^{tree}" 2>/dev/null \
      || stop_need_user WORKER_SESSION_MISMATCH "세션 이관 시점 tree($handoff_tree)와 현재 작업 트리($cur_tree)가 다르고, 이관 시점 tree 가 이 저장소에 없어 무엇이 바뀌었는지 확인할 수 없다 — fresh 세션을 만들지 않는다. 체크포인트를 손으로 고치지 말고 --new 또는 사용자 정리 후 재실행"
    if [ "$handoff_tree" != "$cur_tree" ] && ! worker_handoff_accept "$handoff_tree" "$cur_tree" "$gen"; then
      local accept_id changed
      accept_id="$(worker_handoff_accept_id "$handoff_tree" "$cur_tree")" || env_error "이관 tree 승인 값 계산 실패"
      changed="$(git -c core.quotePath=false diff --no-renames --name-status "$handoff_tree" "$cur_tree" | tr '\t' ' ' | paste -sd, -)" || env_error "이관 시점 뒤 변경 목록 계산 실패"
      stop_need_user WORKER_SESSION_MISMATCH "세션 이관 시점 tree($handoff_tree)와 현재 작업 트리($cur_tree)가 다르다 — 이관 전제 위에서만 fresh 세션을 만든다. 자동 원복 없음. 이관 뒤 바뀐 경로: $changed. 의도하지 않은 변경이면 그 tree 로 명시적으로 되돌리고 재실행한다. 의도한 변경이면 이 경로와 diff(git diff $handoff_tree $cur_tree)를 사용자에게 보이고 승인받은 뒤 $WORK_DIR/worker-handoff.accept 에 다음 값 한 줄을 쓰고 같은 명령으로 재실행한다(완료 unit·계약 유지, 그 뒤 작업 트리가 또 바뀌면 다시 묻는다): $accept_id"
    fi
    if [ "${_HANDOFF_VERIFIED_GEN:-}" != "$gen" ]; then   # run_unit·run_worker 가 각각 검증하므로 같은 세대는 한 번만 기록
      _HANDOFF_VERIFIED_GEN="$gen"
      log "세션 이관 검증 통과 (generation $gen, $(jq -r 'if .version == 2 then "next site \(.next_site)" else "next unit \(.next_unit)" end' "$WORK_DIR/worker-handoff.json")) — fresh 세션으로 계약 문서·context 색인을 다시 받는다"
    fi
  elif [ "$gen" -gt 1 ]; then
    # 교체된 세대인데 세대가 일치하는 이관 정보가 없다(handoff 삭제·변조) — 검증 없는 fresh 세션을 만들지 않는다
    stop_need_user WORKER_SESSION_MISMATCH "worker-session.json 은 generation $gen(교체된 세대)인데 그 세대의 worker-handoff.json 이 없다 — 이관 검증 없이 fresh 세션을 만들지 않는다. 체크포인트를 손으로 고치지 말고 --new 또는 사용자 정리 후 재실행"
  fi
}
ensure_feature_worker_session() {
  local journal="$WORK_DIR/worker-session.json" sid_file="$WORK_DIR/.session-$FEATURE_WORKER_SESSION"
  local cli model effort tier fp legacy jsid backend
  cli="$(role_cli WORKER)" || env_error "WORKER CLI 라우팅 실패"
  backend="$(role_backend WORKER)" || env_error "WORKER backend 라우팅 실패"
  # native 워커의 절대 컨텍스트 상한 형식 검증 — 워커 요청을 새로 내는 모든 경로가 거치는 호출 전 게이트라 첫 호출(저널 생성) 전에도 모델 0회로 멈춘다.
  # WORKER_SESSION_ROTATE_INPUT_TOKENS 값(0 = 교체 비활성 포함)과 무관하다. 다른 backend 에서는 읽지 않는다.
  if [ "$backend" = claude_native ]; then
    case "${WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS:-240000}" in
      ''|*[!0-9]*) env_error "WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS 가 정수가 아님: '${WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS:-240000}'";;
    esac
  fi
  worker_rotation_policy_check   # 교체 정책 설정 형식(모든 backend) — 워커 호출 전에 모델 0회로 멈춘다. 계약 지문에는 들어가지 않는다
  model="$(role_model WORKER)"; effort="$(role_effort WORKER)"
  tier="$(role_service_tier WORKER)" || env_error "WORKER 서비스 등급 확인 실패"
  fp="$(worker_contract_fingerprint)" || env_error "워커 세션 계약 지문 계산 실패 — 워커 규칙 또는 필수 워커 스킬(WORKER_SKILLS) 로드 실패"
  if [ ! -f "$journal" ]; then
    if [ -f "$WORK_DIR/worker-session.migrate" ]; then
      mv "$WORK_DIR/worker-session.migrate" "$WORK_DIR/worker-session.migrate.used.$(date '+%s')" || env_error "마이그레이션 마커 소비 실패"
      log "worker-session.migrate 확인 — 사용자 승인으로 남은 unit 을 새 Feature Worker 세션으로 이어 간다"
    else
      legacy="$(ls "$WORK_DIR"/.session-worker-unit-* "$WORK_DIR/.session-worker" "$WORK_DIR/.session-review-gap" 2>/dev/null | paste -sd, - || true)"
      [ -z "$legacy" ] || stop_need_user WORKER_SESSION_MISSING "worker-session.json 없이 이전 fresh-워커 체계의 세션 파일($legacy)이 남아 있다 — 예전 실행을 묵시적으로 단일 워커 세션으로 마이그레이션하지 않는다. --new 로 새로 시작하거나, 이어 돌리려면 사용자가 $WORK_DIR/worker-session.migrate 파일을 만들고 재실행(유효한 완료 체크포인트는 건너뛰고 첫 미완료 unit 부터 새 세션으로)"
      if ls "$WORK_DIR"/units/*/done.json >/dev/null 2>&1; then
        stop_need_user WORKER_SESSION_MISSING "완료된 unit 체크포인트가 있는데 worker-session.json 이 없다(이 변경 이전의 fresh-워커 실행이거나 저널 삭제) — 자동으로 fresh 세션을 만들어 잇지 않는다. --new 로 새로 시작하거나, 이어 돌리려면 사용자가 $WORK_DIR/worker-session.migrate 파일을 만들고 재실행"
      fi
    fi
    jq -n --arg session "$FEATURE_WORKER_SESSION" --arg cli "$cli" --arg backend "$backend" --arg model "$model" --arg effort "$effort" --arg tier "$tier" \
      --arg fp "$fp" --arg now "$(date '+%FT%T%z')" --argjson v "$WORKER_SESSION_VERSION" \
      '{version:$v, session:$session, cli:$cli, backend:$backend, model:$model, effort:$effort, contract_fingerprint:$fp,
        generation:1, session_bound:false, session_id:null, last_completed_unit_id:null, last_completed_tree:null, created_at:$now}
        + (if $tier=="" then {} else {service_tier:$tier} end)' \
      > "$journal.tmp" && mv "$journal.tmp" "$journal" || env_error "worker-session.json 기록 실패"
    log "Feature Worker 세션 저널 생성: $journal (cli $cli, backend $backend, $model/$effort)"
    return 0
  fi
  jq -e --argjson v "$WORKER_SESSION_VERSION" '.version==$v' "$journal" >/dev/null 2>&1 \
    || stop_need_user WORKER_SESSION_MISMATCH "worker-session.json 버전이 다르다(기대 $WORKER_SESSION_VERSION) — 다른 형식의 세션 저널을 해석하지 않는다. --new 또는 사용자 정리 후 재실행"
  local mism stored rebind_fp=""
  # 재결속으로만 달라진 지문이면 나머지 전제·저널↔원장 불변식은 옛 지문으로 그대로 확인하고, 워커를 부르기 직전에 새 세대로 넘긴다
  stored="$(jq -r '.contract_fingerprint // ""' "$journal")"
  if [ "$stored" != "$fp" ] && worker_session_rebind_only "$stored"; then rebind_fp="$fp"; fp="$stored"; fi
  # backend 필드는 저널 포맷의 호환 확장이다(버전 불변): 없는 저널은 cli 에서 유도한다(claude → claude_cli, codex → codex_cli). 그래서 `claude -p` 로
  # 진행 중이던 피처를 native 로 바꿔 실행하면 여기서 멈춘다 — 묵시적 마이그레이션 없음.
  mism="$(jq -r --arg cli "$cli" --arg backend "$backend" --arg model "$model" --arg effort "$effort" --arg tier "$tier" --arg fp "$fp" \
    '[ (select(.cli!=$cli)       | "cli \(.cli)→\($cli)"),
       ((.backend // (if .cli=="codex" then "codex_cli" else "claude_cli" end)) as $jb | select($jb!=$backend) | "backend \($jb)→\($backend)"),
       (select(.model!=$model)   | "model \(.model)→\($model)"),
       (select(.effort!=$effort) | "effort \(.effort)→\($effort)"),
       ((.service_tier // "") as $jt | select($jt!=$tier) | [$jt, $tier] | map(if .=="" then "미설정" else . end) | "service_tier \(.[0])→\(.[1])"),
       (select(.contract_fingerprint!=$fp) | "워커 규칙·프롬프트 계약 지문") ] | join(", ")' "$journal")"
  [ -z "$mism" ] || stop_need_user WORKER_SESSION_MISMATCH "Feature Worker 세션 전제가 저널(worker-session.json)과 다르다($mism) — 다른 전제의 세션을 자동 resume 하지 않고 자동으로 새 세션을 만들지도 않는다. 설정·규칙을 피처 시작 시점으로 되돌려 재실행하거나, 의도한 변경이면 --new(또는 사용자가 재시작 방식을 명시)"
  if [ "$backend" = claude_native ]; then
    # native Agent: agent id 는 원장(.session-<key>.native.json) 한 곳에서만 관리한다 — codex 와 같은 불변식(저널의 결속 여부 ↔ 원장 존재).
    local nledger nbound
    nledger="$(native_session_ledger "$FEATURE_WORKER_SESSION")"
    nbound="$(jq -r '.session_bound // false' "$journal")"
    if [ "$nbound" = true ] && [ ! -f "$nledger" ]; then
      stop_need_user WORKER_SESSION_MISMATCH "worker-session.json 은 session_bound=true 인데 native Agent 세션 원장($nledger)이 없다 — 수용된 세션이 소실됐다. 자동으로 fresh Agent 를 만들지 않는다. 원장을 복구하거나 --new(또는 사용자가 재시작 방식을 명시)"
    elif [ "$nbound" != true ] && [ -f "$nledger" ]; then
      stop_need_user WORKER_SESSION_MISMATCH "native Agent 세션 원장($nledger)은 확정돼 있는데 worker-session.json 은 미결속(session_bound=false)이다 — 불일치 위에서 자동 재개도 자동 fresh 도 하지 않는다. 원장과 저널을 확인한 뒤 사용자가 정리하고 재실행(--new 포함)"
    elif [ "$nbound" = true ]; then
      # 원장 전체(형식·key/role·모델·effort·계약·project_root·agent 정의·부모 세션)를 요청 발행과 같은 검사로 확인한다. 그 Agent 는 그것을 만든 메인 세션에서만
      # 재개할 수 있으므로 세션이 바뀌었으면(/clear·새 대화) 조용히 새 Agent 로 잇지 않는다 — 경계 재평가가 원장을 은퇴시키기 전에 여기서 멈춘다.
      worker_native_ledger_gate "Feature Worker 세션 전제 확인"
    else
      worker_handoff_gate_for_fresh "$journal" "$fp"
    fi
  elif [ "$cli" = claude ]; then
    jsid="$(jq -r '.session_id // ""' "$journal")"
    if [ -n "$jsid" ]; then
      [ -f "$sid_file" ] && [ "$(cat "$sid_file")" = "$jsid" ] \
        || stop_need_user WORKER_SESSION_MISMATCH "저널의 Feature Worker 세션 ID($jsid)와 CLI 세션 파일($sid_file: $([ -f "$sid_file" ] && cat "$sid_file" || echo 없음))이 다르다 — 그 세션 없이 자동으로 fresh 워커를 만들어 잇지 않는다. 사용자가 복구(세션 파일 원복) 또는 재시작(--new / worker-session 정리) 방식을 명시하라"
    elif [ -f "$sid_file" ]; then
      # 첫 수용 뒤 저널 동기화 전에 죽은 경우 — 수용이 확정된(commit 된) 세션 ID 이므로 저널에 반영하고 잇는다
      worker_session_set_id "$(cat "$sid_file")" || env_error "worker-session.json 세션 ID 동기화 실패"
      log "Feature Worker 세션 ID 를 세션 파일에서 저널로 동기화: $(cat "$sid_file")"
    elif jq -e '.session_bound==true' "$journal" >/dev/null 2>&1; then
      # 결속 기록은 있는데 세션 증거(ID·세션 파일)가 모두 없다 — 소실이지 '아직 미생성'이 아니다. 자동 fresh 금지.
      stop_need_user WORKER_SESSION_MISMATCH "worker-session.json 은 session_bound=true 인데 세션 ID 도 CLI 세션 파일($sid_file)도 없다 — 수용된 세션이 소실됐다. 자동으로 fresh 세션을 만들지 않는다. 세션 파일을 복구하거나 --new(또는 사용자가 재시작 방식을 명시)"
    else
      worker_handoff_gate_for_fresh "$journal" "$fp"
    fi
  fi
  if [ "$cli" = codex ]; then
    # codex thread_id 는 원장(.session-<key>.codex.json) 한 곳에서만 관리한다 — 저널은 결속 여부(session_bound)만 기록하고
    # 두 파일의 불변식을 대조한다. 원장 내용(모델·effort·계약·thread_id)의 호출 전 대조는 codex_session_begin 이 한다.
    local ledger bound
    ledger="$(codex_session_ledger "$FEATURE_WORKER_SESSION")"
    bound="$(jq -r '.session_bound // false' "$journal")"
    if [ "$bound" = true ] && [ ! -f "$ledger" ]; then
      # '아직 세션 미생성'(false + 원장 없음)과 달리 이것은 수용된 세션의 소실이다 — 자동 fresh 금지
      stop_need_user WORKER_SESSION_MISMATCH "worker-session.json 은 session_bound=true 인데 codex 세션 원장($ledger)이 없다 — 수용된 세션이 소실됐다. 자동으로 fresh 세션을 만들지 않는다. 원장을 복구하거나 --new(또는 사용자가 재시작 방식을 명시)"
    elif [ "$bound" != true ] && [ -f "$ledger" ]; then
      # accept(원장 확정)와 저널 갱신 사이에 죽은 경우 포함 — 두 기록의 불일치 위에서 조용히 resume 하지 않는다
      stop_need_user WORKER_SESSION_MISMATCH "codex 세션 원장($ledger)은 확정돼 있는데 worker-session.json 은 미결속(session_bound=false)이다 — 불일치 위에서 자동 resume 도 자동 fresh 도 하지 않는다. 원장과 저널을 확인한 뒤 사용자가 정리하고 재실행(--new 포함)"
    elif [ "$bound" != true ]; then
      # 미결속 + 원장 없음: generation 1 이면 아직 미생성, 교체된 세대면 handoff 검증을 통과해야 새 exec 를 연다
      worker_handoff_gate_for_fresh "$journal" "$fp"
    fi
  fi
  [ -n "$rebind_fp" ] || return 0
  _WORKER_REBIND_PENDING=1
  [ "${FUNCNAME[1]:-}" = run_worker ] || return 0
  worker_session_rebind_rotate "$rebind_fp"
  worker_handoff_gate_for_fresh "$journal" "$rebind_fp"
}
