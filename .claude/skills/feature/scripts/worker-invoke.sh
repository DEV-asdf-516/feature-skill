#!/usr/bin/env bash
# =============================================================
# 워커 호출 — feature-run.sh 가 source 하는 공용 함수 (실행 파일이 아니다)
# 파일 경로: .claude/skills/feature/scripts/worker-invoke.sh
#
# run_worker 는 원래 feature-run.sh 안의 인라인 함수였고 본문은 그대로다. 파일만 분리한 이유는 하나 —
# tests/worker-regression.sh 가 검증자·리뷰어·수정자 없이 **production 워커 호출 경로 그대로**(프롬프트 조립·WORKER_RULES·
# REFERENCE CODE·implementation-context·스키마·WORKER_MODEL/EFFORT·CLI 라우팅·usage 기록·사후 게이트)를 1회 호출해
# 실제 WORKER_MODEL 의 material-contract 충실도를 재기 위해서다. 테스트용 별도 워커 구현·프롬프트·CLI 인자 복제는 없다.
#
# 호출자 계약(feature-run.sh 와 worker-regression.sh 가 동일하게 제공):
#   로더(scripts/lib/bootstrap.sh)가 먼저 source 되어 있고, 현재 디렉터리가 저장소 루트(WORK_DIR 상대 경로)다.
#   함수: log, env_error(exit 1), stop_need_user(reason detail → exit 2), stop_need_docs(reason detail → exit 3)
#   변수: SKILL_DIR, WORKER_SCHEMA, WORKER_RESULT, STAGE, 선택 RUN_TAG / TEST_LOG / REVIEW_FILE+GAP_CONTEXT+DOC_GAP_REVIEW(review-gap 호출)
#   UNDECIDED(DOC_GAP·USER_DECISION 모두) 는 impl 재합의가 아니라 doc-gap-resume.json + NEED_USER(UNDECIDED) 다.
# =============================================================

# ---------- 워커 호출 ----------
# run_worker <prompt-file> [unit-dir]
#   unit-dir 없음: 전체 피처 호출. RUN_TAG 기본(worker, verify 의 worker-fix.md)은 결과 $WORKER_RESULT, tree 는 $WORK_DIR/worker-*.tree.
#                  RUN_TAG=review-gap(worker-review-gap.md)은 결과 $WORK_DIR/review-gap-result.json, tree 는 $WORK_DIR/review-gap-*.tree.
#                  RUN_TAG=check-fix-NN(worker-check-fix.md — 리뷰 전 프로젝트 빠른 검사 위반 수정, TEST_LOG = 검사 진단 로그)은 결과 $WORK_DIR/check-fix-NN-result.json.
#   unit-dir 있음: 구현 단위 호출. 계약 정본의 그 unit closure 를 ${UNIT_CONTRACT}(TOON), unit-dir/unit.json 의 scope 를 ${UNIT_SCOPE}(compact JSON)로 렌더링하고, 결과·tree·원문 로그를 unit-dir/<RUN_TAG>-* 에 남기며,
#                  전체 범위 검사 뒤에 unit-dir/scope.json 으로 같은 write-set 검사를 한 번 더 한다(UNIT_SCOPE_VIOLATION). units manifest 불변도 본다.
#   RUN_TAG (기본 worker): 산출물 접두(unit 의 test-fix 호출은 test-fix-NN). TEST_LOG 는 템플릿 변수로만 쓰인다.
# 세션: 모든 워커 호출(unit·test-fix·verify 의 worker-fix·review-gap)은 Feature 당 하나의 세션($FEATURE_WORKER_SESSION)을 쓴다 —
#        최초 호출이 --session-id, 이후엔 --resume(claude 라우팅일 때. codex exec 는 무상태라 이름이 같아도 호출마다 fresh 다).
#        Unit 은 구현·검증·재개 단위고 세션 단위가 아니다 — 러너가 Unit 마다 CLI 를 다시 부르되 같은 세션을 턴으로 이어 쓴다.
#        전제(cli·모델·effort·워커 규칙 지문)는 worker-session.json 저널로 고정하고, 불일치하면 자동 resume 도 자동 fresh 도 없이 멈춘다.

# ---------- Feature 단일 워커 세션 저널 ----------
# worker-session.json: {version, session, cli, model, effort, contract_fingerprint, generation, session_bound, session_id, last_completed_unit_id, last_completed_tree, created_at}
#   책임 분리 — 저널은 Feature Worker 의 실행 상태·계약·세대·unit 진행만 담는다. 실제 세션 ID 는 CLI 어댑터 한 곳에서만 관리한다:
#     claude 는 .session-feature-worker(평문 UUID — session_id 필드는 과도기 중복), codex 는 .session-feature-worker.codex.json 원장(thread_id).
#   codex thread_id 는 저널에 복사하지 않는다. 대신 session_bound(세션 연결 여부)만 둔다 — role_session_accept 성공 뒤에만 true 가 되고,
#   "아직 세션을 만들지 않음(false + 원장 없음)"과 "원장 소실(true + 원장 없음)"을 구별해 후자는 WORKER_SESSION_MISMATCH 로 멈춘다.
#   session_id 는 첫 '수용' 뒤 CLI 세션 파일(.session-feature-worker)에서 동기화된다(codex 는 null 유지).
#   세션 1개 ≠ 결과 파일 1개 — unit 별 산출물·호출별 usage 기록은 기존대로 분리된다.
#   Validator/Reviewer/Fixer 세션과 혼용하지 않고, 다른 피처·worktree 와도 공유하지 않는다(저널·세션 파일 모두 WORK_DIR 안).
FEATURE_WORKER_SESSION="feature-worker"
WORKER_SESSION_VERSION=1
# Feature Worker 세션 관리(scripts/worker-session.sh)
[ -f "$SKILL_DIR/scripts/worker-session.sh" ] || env_error "스크립트 없음: worker-session.sh (Feature Worker 세션 관리) — scripts/ 가 서로 다른 버전이다(혼합 설치). $(runtime_repair_hint)"
source "$SKILL_DIR/scripts/worker-session.sh"


# native 워커 요청의 불변 입력 지문(NATIVE_INPUT_FP): 워커가 읽기만 하는 계약 입력(설계 4.10 워커 항목) — 워커 계약 지문(워커 규칙: core_rules +
# conventions 계약 내용 + WORKER_SKILLS · 워커 프롬프트 · 결과 스키마), unit 호출이면 unit closure 의 local/global 지문 · projection 의 unit.json/scope.json ·
# 앞 unit 확정 사실, unit 밖 호출이면 정본·원장·feature-scope projection, 그리고 검사 계획 지문. 요청 발행 때와 재실행 pass 의 수용 직전에 같은 함수로 계산해 브리지가 대조한다
# (재실행 pass 는 프롬프트를 다시 조립하지 않으므로 prompt 해시 대조가 없다 — 이 지문이 '요청 뒤 계약이 바뀌었는가'의 유일한 판정이다).
# 워커가 정상적으로 바꾸는 소스 파일은 넣지 않는다. 범위 안 conventions.md 는 계약 내용(워커 기준선)으로 들어가므로 워커가 그 파일을 고쳐도 지문은 그대로다.
worker_native_input_fingerprint() { # [unit-dir]
  local contract
  contract="$(worker_contract_fingerprint)" || return 1
  {
    printf 'worker-native-input-v2\0%s\0' "$contract"
    if [ -n "${1:-}" ]; then
      unit_contract_current "$(jq -r '.id' "$1/unit.json")" || exit 1
      printf 'unit-contract\0%s\0%s\0' "$UC_LOCAL" "$UC_GLOBAL"
      _fingerprint_files "$1/unit.json" "$1/scope.json" "$IMPL_CONTEXT_FILE"
    else
      _fingerprint_files "$CONTRACT_FILE" "$DECISIONS_JOURNAL" "$WORK_DIR/feature-scope.json"
    fi
    # 검사 계획(선택): 요청 발행 뒤 검사 설정(명령·제한 시간)·안내 문서 내용·워커가 고칠 수 없는 선언 정책 파일이 바뀌면 낡은 안내를 받은 결과다(쓰기 범위 = unit scope / feature scope). 검사·안내 문서가 전부 미설정이면 아무것도 더하지 않는다(지문 불변).
    if declare -F check_plan_input_fingerprint >/dev/null; then
      local plan_fp plan_scope="$FEATURE_SCOPE_FILE"
      [ -z "${1:-}" ] || plan_scope="$1/scope.json"
      plan_fp="$(check_plan_input_fingerprint "${1:-$WORK_DIR}/check-plan.json" "$plan_scope")" || return 1
      [ -z "$plan_fp" ] || printf 'check-plan\0%s\0' "$plan_fp"
    fi
  } | sha256_stdin
}

# ---------- [Added] 해결된 unit 미결정의 재개 컨텍스트 (P0-3) ----------
# unit 워커가 UNDECIDED 로 멈춘 뒤 사용자 답이 원장에 붙고 러너가 체크포인트를 WORKER_PENDING 으로 수리했을 때,
# 같은 unit 의 다음 워커 턴에만 "원 질문·선택지·답(원문) + 그 gap key 를 가진 DEC id"를 ${GAP_CONTEXT} 로 넣는다(설계 4.11 [RESOLVED GAPS]). 연결은 key 로만 한다 —
# doc-gap-resume.json 의 gaps[].key(<unit-id>#<n>[@m]) 와 원장 USER_DECISION 의 link.key, 정본 DEC 의 resolved_gap_refs. 다른 unit 의 gap 은 넣지 않는다.
# DEC id 는 이 unit 의 closure(feature-contract closure 출력 local.json)에서 읽는다.
# 정상 최초 호출(체크포인트 없음/다른 unit/미수리)에는 빈 문자열이다. 답이 없는 항목은 doc_gap_resolved_current 가 거르므로 여기 오지 않는다.
# 부산물: unit-dir/resolved-gaps.json(이번 턴에 전달한 해결 항목 — RESOLVED_GAP_REPEATED 판정의 근거). 모델 호출 없음.
unit_resolved_gaps_json() { # unit-id → JSON 배열([{key,tag,question,options,location,answer,decision,decs}]) 또는 빈 출력
  local id="$1" tag answer rows='[]'
  [ -f "$DOC_GAP_RESUME" ] || return 0
  [ "$(doc_gap_next_step)" = WORKER_PENDING ] && [ "$(doc_gap_field '.origin')" = worker ] && [ "$(doc_gap_field '.unit_id')" = "$id" ] || return 0
  doc_gap_resolved_current || return 0
  unit_contract_current "$id" || return 1
  while IFS= read -r tag; do
    answer="$(doc_gap_answer_line "$tag")"
    [ -n "$answer" ] || return 0   # 일부만 해결된 상태는 해결로 추정하지 않는다(러너가 먼저 막지만 fail-closed)
    rows="$(printf '%s' "$rows" | jq -c --arg tag "$tag" --argjson a "$answer" --slurpfile g "$DOC_GAP_RESUME" --slurpfile l "$UC_DIR/local.json" \
      '. + [ ($g[0].gaps[] | select(.tag==$tag) | {key, tag, question, options, location, answer:$a.answer, decision:$a,
              decs:[$l[0].records[] | select((.id | startswith("DEC-")) and ((.resolved_gap_refs // []) | index($tag)) != null) | .id]}) ]')"
  done < <(jq -r --arg p "$id#" '.gaps[] | select(.key|startswith($p)) | .tag' "$DOC_GAP_RESUME")
  [ "$(printf '%s' "$rows" | jq 'length')" -gt 0 ] || return 0
  printf '%s' "$rows"
}
# RESOLVED_GAP_REPEATED 가드(unit-dir/resolved-gap-repeated.json): 활성이면 현재 작업 트리가 expected(반복 턴 이전 tree)와 같아야 통과(가드 비활성화).
# 다르면 1 — 호출자가 모델 호출 없이 중단. 반복 턴의 변경은 이미 결정된 사항을 모른 채 만들어졌으므로 자동으로 이어 받지 않는다(자동 원복도 없음).
require_resolved_gap_repeated_guard_resolved() { # unit-dir
  local g="$1/resolved-gap-repeated.json" expected current
  [ -f "$g" ] || return 0
  jq -e '.active == true' "$g" >/dev/null 2>&1 || return 0
  expected="$(jq -r '.expected' "$g")"
  current="$(snapshot_worktree_tree)" || return 1
  if [ "$current" != "$expected" ]; then
    echo "[STOP] 직전 워커 턴($(jq -r '.label' "$g"))이 이미 결정된 미결정을 다시 반환했고 그 턴의 코드 변경이 남아 있음 — 기대: $expected / 현재: $current. 자동 복구하지 않음." >&2
    return 1
  fi
  jq '.active = false' "$g" > "$g.tmp" && mv "$g.tmp" "$g"
}
# 반복 판정: 해결 항목(resolved-gaps)과 이번 결과의 undecided 를 '질문 + 위치(location)' 완전 일치(공백 trim)로 대조한다 — 질문 문자열만 비교하면
# 같은 문구가 다른 위치에서 새로 생긴 미결정을 오탐한다. 출력: 반복 항목 JSON 배열(없으면 []).
resolved_gap_repeated_items() { # resolved-gaps-json result-path
  jq -c --argjson rg "$1" '
    def norm: (. // "") | gsub("^\\s+|\\s+$"; "");
    [ .undecided[] | (.decision_needed|norm) as $q | (.location|norm) as $loc
      | ($rg[] | select((.question|norm) == $q and (.location|norm) == $loc)) as $r
      | {key:$r.key, tag:$r.tag, question:$r.question, location:$r.location, answer:$r.answer, returned:{location, decision_needed, options, kind}} ]' "$2"
}
unit_resolved_gap_context() { # resolved-gaps-json → 프롬프트 블록 텍스트(질문·선택지·답은 원장 USER_DECISION 원문 그대로)
  printf '%s' "$1" | jq -r '.[] | "- [\(.key)] (\(.location)) user decision \(.decision.id) — question: \(.decision.question)\n  options: \((.decision.options // .options) | join(" | "))\n  answer: \(.decision.answer)\n  reflected in: \(if (.decs | length) > 0 then (.decs | join(", ")) + " — reread that DEC in [UNIT CONTRACT] and implement it as is" else "none (no DEC in this unit closure carries this gap key)" end)"'
}

# ---------- [Added: GOAL-44] 워커 규칙 원문 위치 · 압축 관측 ----------
# 짧은 재명시에 싣는 규칙 원문 경로(현재 worktree 기준) — 워커가 턴 도중 압축을 겪어도 기억 대신 디스크에서 다시 읽을 수 있게 한다.
worker_rules_source_paths() {
  local out="$CORE_RULES_FILE" name file
  [ -f "$CONVENTIONS_FILE" ] && out="$out, $CONVENTIONS_FILE"
  if [ "${#WORKER_SKILLS[@]}" -gt 0 ]; then
    for name in "${WORKER_SKILLS[@]}"; do file="$(worker_skill_file "$name")" && out="$out, $file"; done
  fi
  printf '%s' "$out"
}
# 워커 CLI 이벤트 로그에 컨텍스트 압축 이벤트가 있는가(claude stream-json 의 system/compact_boundary, codex 이벤트의 *compact* type).
# 도구 출력 안의 같은 문자열은 JSON 문자열로 escape 돼 있어 맞지 않는다. 오탐은 다음 턴 규칙 원문 1회 재전달일 뿐이다(세션·게이트 무영향).
worker_log_shows_compaction() { # raw-log-path
  local f
  # native 재실행 pass 의 캡처(훅이 전사에서 판정한 compaction_observed): boolean false 일 때만 압축 없음 — true·누락·다른 타입(옛 캡처 포함)은 압축 관측(불명 포함)이다
  if [ -f "$1.capture.json" ] && ! jq -e '.compaction_observed == false' "$1.capture.json" >/dev/null 2>&1; then return 0; fi
  for f in "$1.stream.jsonl" "$1.events.jsonl" "$1"; do
    [ -f "$f" ] || continue
    grep -Eq '"subtype"[[:space:]]*:[[:space:]]*"compact_boundary"|"type"[[:space:]]*:[[:space:]]*"[A-Za-z_.]*compact[A-Za-z_.]*"' "$f" 2>/dev/null && return 0
  done
  # Codex App Server 원문 로그는 형식이 다르다(JSON-RPC 알림): thread/compacted 알림 또는 contextCompaction item.
  if [ -f "$1.appserver.jsonl" ]; then
    grep -Eq '"method"[[:space:]]*:[[:space:]]*"thread/compacted"|"type"[[:space:]]*:[[:space:]]*"contextCompaction"' "$1.appserver.jsonl" 2>/dev/null && return 0
  fi
  return 1
}
# 저널(worker-session.json)의 세대 — 규칙 epoch·문맥 사슬의 세대 대조와 native usage 표식이 같이 쓴다. 저널이 없거나 읽지 못하면 빈 출력(실패시키지 않는다).
worker_journal_generation() { jq -r '.generation // 1' "$WORK_DIR/worker-session.json" 2>/dev/null || true; }
# 문맥 full 블록의 전송 표현(설계 4.12 compact JSON): 단일 객체 · 중복 key 없음(리프 경로와 닫힌 컨테이너 경로가 겹치지 않음 — 같은 key 가 객체·배열·스칼라로 반복돼도 잡는다) · 정수 절댓값 < 2^53 을 확인한 뒤 jq -c.
# plain jq 는 중복 key 를 조용히 합치고 빈 입력을 성공으로 끝내므로 렌더링 전에 원본 파일로 검증한다. 실패면 1(호출자가 모델 호출 전 env_error). 저장 파일·스냅샷·SHA 는 원본 그대로다.
impl_context_compact() { # context-file → compact JSON
  jq -se 'length == 1 and (.[0] | type) == "object" and all(.[0] | .. | numbers; . != floor or length < 9007199254740992)' "$1" >/dev/null 2>&1 || return 1
  [ -z "$(jq -c --stream 'if length == 2 then .[0] else .[0][:-1] end' "$1" | sort | uniq -d)" ] || return 1
  jq -c . "$1"
}

run_worker() { # prompt-file [unit-dir]
  local prompt_file="$1" unit_dir="${2:-}" tag="${RUN_TAG:-worker}"
  local prompt worker_rules reference_code ref_blocks="" result out_dir tree_prefix unit_contract="" unit_scope_block="" feature_contract="" unit_id="" unit_scope=""
  # 세션은 산출물 경로와 달리 분기하지 않는다 — Feature 전체가 하나의 Worker 세션이다(상단 저널 참고)
  local session="$FEATURE_WORKER_SESSION"
  if [ -n "$unit_dir" ]; then
    unit_id="$(jq -er '.id' "$unit_dir/unit.json")" || env_error "unit.json 읽기 실패: $unit_dir"
    out_dir="$unit_dir"; result="$unit_dir/$tag-result.json"; tree_prefix="$unit_dir/$tag"; unit_scope="$unit_dir/scope.json"
  elif [ "$tag" = worker ]; then
    out_dir="$WORK_DIR/reviews"; result="$WORKER_RESULT"; tree_prefix="$WORK_DIR/worker"
  else
    # 전체 호출이지만 다른 RUN_TAG(review-gap): 결과·tree 를 태그 이름으로 남겨 unit 결과를 합친 worker-result.json 을 덮어쓰지 않는다
    out_dir="$WORK_DIR/reviews"; result="$WORK_DIR/$tag-result.json"; tree_prefix="$WORK_DIR/$tag"
  fi
  # ---------- native Agent 인계: 호출 지점 식별과 재실행 pass 판정 ----------
  # native 로 라우팅된 워커 호출은 두 번의 러너 실행에 걸친다(scripts/native-agent-bridge.sh): 1차는 요청을 발행하고 exit 42, 재실행 pass 는 캡처된 결과를 받는다.
  # 재실행 pass 에서는 Agent 가 이미 작업 트리를 바꾼 뒤다 — 아래 '호출 전' 구간(가드·세션 전제·프롬프트 조립·호출 전 지문/tree)을 다시 돌리면
  # 호출 전 기준이 Agent 의 변경으로 덮여 index·manifest·기준선·write-set 게이트가 무력화되고, 재개 판정들이 '호출 중 중단'으로 오판한다.
  # 그래서 1차 실행이 요청에 저장한 호출 전 상태(native_pre_put)를 그대로 복원해 호출 뒤 게이트를 원래 기준으로 돌린다. 다른 backend 는 종전 경로 그대로다.
  NATIVE_SLOT_SCOPE="${unit_id:-${NATIVE_WORKER_SITE:-feature}}"
  local native_resume=0
  local stamp="" raw="" index_before="" index_after worker_rc before_tree="" after_tree violations scope_hash_before="" scope_hash_after baseline_before="" baseline_after units_hash_before="" contract_guard_before=""
  local gap_context="${GAP_CONTEXT:-}" resolved_gaps="" delivery=""
  local check_plan_file="${unit_dir:-$WORK_DIR}/check-plan.json"
  if native_resume_active WORKER "$tag"; then native_resume=1; fi
  if [ "$native_resume" -eq 0 ]; then
  # 직전 실행이 기준선 변조로 멈췄으면 복구 전에는 워커를 부르지 않는다(변조된 값을 새 기준선으로 읽는 재실행 우회 차단)
  require_baseline_guard_resolved \
    || stop_need_user SCOPE_BASELINE_CHANGED "worker-baseline.tree 가 직전 중단 시점의 기대값($(jq -r .expected "$BASELINE_GUARD"))으로 복구되지 않음 — 되돌린 뒤 재실행. 자동 복구 없음"
  # 직전 워커 호출 결과가 불확실한 채 남은 변경 위에 같은 워커를 다시 부르지 않는다(사용자가 호출 전 tree 로 복구한 뒤에만)
  require_worker_outcome_guard_resolved \
    || stop_need_user WORKER_OUTCOME_UNCERTAIN "직전 워커 호출($(jq -r '.label' "$WORKER_OUTCOME_GUARD"))의 완료 여부가 불확실한데 작업 트리가 호출 전 tree($(jq -r '.expected' "$WORKER_OUTCOME_GUARD"))로 복구되지 않음 — 되돌린 뒤 재실행. 자동 원복·자동 재호출 없음"
  # [Added] 직전 턴이 이미 해결된 미결정을 다시 돌려보내 멈췄으면(RESOLVED_GAP_REPEATED 가드) 그 턴의 코드 변경을 사용자가 확인하고
  # 작업 트리를 그 턴 이전 tree(expected)로 되돌리기 전에는 같은 턴을 반복하지 않는다(worker-outcome 가드와 같은 fail-closed, 자동 원복 없음).
  # 되돌려졌으면 가드를 비활성화하고 같은 세션의 워커 턴을 다시 돈다. 가드 파일 삭제는 복구가 아니다(문서 계약).
  if [ -n "$unit_dir" ]; then
    require_resolved_gap_repeated_guard_resolved "$unit_dir" \
      || stop_need_user RESOLVED_GAP_REPEATED "unit $unit_id: 직전 워커 턴이 이미 사용자가 결정한 미결정($(jq -r '[.repeated[].key] | join(",")' "$unit_dir/resolved-gap-repeated.json"))을 같은 질문·같은 위치로 다시 반환해 멈췄고, 그 턴의 코드 변경이 아직 남아 있다(기대 tree: $(jq -r .expected "$unit_dir/resolved-gap-repeated.json") / 현재: $(snapshot_worktree_tree)). 변경을 확인(git diff <expected> <observed>)한 뒤 작업 트리를 기대 tree 로 되돌리고 원장의 답과 정본 DEC 반영(resolved_gap_refs 에 그 gap key 를 가진 DEC 가 이 unit closure 에 실제로 있는지)을 확인해 재실행하면 같은 세션의 워커 턴이 다시 돈다 — 자동 원복·자동 재시도·세션 초기화 없음(근거: $unit_dir/resolved-gap-repeated.json). 계약을 더 고쳐야 하면 기존 post-DOC_GAP 계약대로 doc-gap-resume.json 을 치우고 재실행(impl 재합의)"
  fi
  # 세션 전제(저널) 확정·검증 — 불일치는 모델 호출 0회로 멈춘다
  ensure_feature_worker_session
  # 턴 구분: 이 key 의 '수용된' 세션이 있으면(claude 평문 파일 또는 codex 원장 — session_exists) 후속 턴(resume)이다 —
  # 공통 규칙은 최초 턴에 이미 세션에 있으므로 전체를 중복 주입하지 않고 짧은 재명시만 넣는다(참조 블록은 아래 확인 집합으로 따로 정한다).
  # 실제 강제는 러너의 shell 게이트(write-set·index·manifest)가 하므로 재명시가 잊혀도 통과하지 않는다.
  # unit 템플릿 본문(턴별 필수 계약)은 매 턴 그대로 간다.
  local resumed_turn=0
  session_exists "$FEATURE_WORKER_SESSION" && resumed_turn=1
  # [Added: GOAL-44] 규칙 원문 재전달 경계 — 최초 턴에 넣은 [CORE RULES]/[PROJECT CONVENTIONS]/[WORKER SKILL] 를 모델 기억만으로 신뢰하지 않는다.
  # 같은 세션을 잇는 턴이라도 아래 경계에서는 지금 디스크의 원문(load_worker_rules — worktree 의 현재 파일)을 다시 싣는다:
  #   ① 이 러너 실행의 첫 워커 턴(중단 뒤 재실행·장기 재개)  ② 작업 단위가 바뀜(새 unit 시작, unit → verify worker-fix / review-gap)
  #   ③ 직전 워커 호출의 이벤트 로그에서 컨텍스트 압축이 관측됨
  # 같은 unit 의 test-fix 반복처럼 경계가 아닌 턴은 짧은 필수 불변식 + 원문 경로만 받는다(매 턴 전문 중복 삽입 없음).
  # 판단 근거는 프로세스 메모리뿐이다(새 상태 파일 없음) — 러너가 다시 뜨면 ① 이 되므로 과소 전달 방향으로는 틀리지 않는다.
  # 세션·저널·handoff·계약 지문·Shell 게이트는 건드리지 않는다: 재전달은 프롬프트 본문일 뿐이고 fresh 세션을 만들지 않는다.
  # ④ epoch 를 세운 뒤 저널 세대가 바뀜. 사슬 단절(chain_break — 세대 변경·압축 관측)은 규칙 사유 우선순위와 따로 정한다: 작업 단위가 바뀌어도 문맥 사슬은 끊겼을 수 있다.
  # 두 값 모두 아래 epoch·세대 덮어쓰기와 압축 플래그 초기화 전에 읽은 전역으로 정한다.
  local rules_epoch="${unit_id:-$tag}" rules_recheck="" rules_recheck_en="" rules_boundary="" chain_break="" chain_break_reason="" journal_gen
  journal_gen="$(worker_journal_generation)"
  if [ "$resumed_turn" -eq 1 ]; then
    if [ -z "${_WORKER_RULES_EPOCH:-}" ]; then rules_boundary=first; rules_recheck="러너 (재)실행 뒤 첫 워커 턴"; rules_recheck_en="first worker turn after a runner (re)start"
    elif [ "$_WORKER_RULES_EPOCH" != "$rules_epoch" ]; then rules_boundary=unit; rules_recheck="작업 단위 변경 ($_WORKER_RULES_EPOCH → $rules_epoch)"; rules_recheck_en="work unit changed ($_WORKER_RULES_EPOCH → $rules_epoch)"
    elif [ "${_WORKER_RULES_GEN:-}" != "$journal_gen" ]; then rules_boundary=generation; rules_recheck="워커 세션 세대 변경 (${_WORKER_RULES_GEN:-} → $journal_gen)"; rules_recheck_en="worker session generation changed (${_WORKER_RULES_GEN:-} → $journal_gen)"
    elif [ "${_WORKER_COMPACTION_SEEN:-0}" = 1 ]; then rules_boundary=compaction; rules_recheck="직전 워커 호출에서 컨텍스트 압축 관측"; rules_recheck_en="context compaction observed in the previous worker call"
    fi
    if [ -n "${_WORKER_RULES_EPOCH:-}" ]; then
      if [ "${_WORKER_RULES_GEN:-}" != "$journal_gen" ]; then chain_break=generation; chain_break_reason="워커 세션 세대 변경 (${_WORKER_RULES_GEN:-} → $journal_gen)"
      elif [ "${_WORKER_COMPACTION_SEEN:-0}" = 1 ]; then chain_break=compaction; chain_break_reason="직전 워커 호출에서 컨텍스트 압축 관측"
      fi
    fi
  fi
  if [ "$resumed_turn" -eq 1 ]; then
    worker_rules="[CORE RULES]
(The [CORE RULES]/[PROJECT CONVENTIONS]/[WORKER SKILL] blocks delivered in the first turn of this Feature Worker session remain the contract for this turn. Mandatory constraints restated: no edits outside the current unit scope · no implementing later units in advance · no out-of-scope refactoring or cleanup · no git commit/push · no git index operations · no file deletion · no full test-suite runs · final output only as the result JSON schema. If session memory conflicts with the documents or current code, judge in the order agreed documents → current code → session memory; if the context was compacted or resumed, reread $WORK_DIR/implementation-context.json and the agreed documents. If you do not remember the rule text or are unsure, do not guess; reread it from disk: $(worker_rules_source_paths))"
    if [ -n "$rules_recheck" ]; then
      # 경계 턴: 현재 파일 원문 전체. conventions 가 기준선과 달라졌어도 여기 실리는 것이 현재 파일이므로 아래 drift 블록은 따로 붙이지 않는다.
      local rules_full drift_note=""
      rules_full="$(load_worker_rules)" || env_error "워커 규칙 또는 필수 워커 스킬(WORKER_SKILLS) 로드 실패 — 워커를 실행하지 않음"
      if conventions_drifted_from_contract; then drift_note=" This feature changed conventions.md — the current full file is the [PROJECT CONVENTIONS] block below, and it replaces the first-turn block."; fi
      worker_rules="$worker_rules

[RULES RECHECK — rules resent: $rules_recheck_en]
(Below is the rule text currently on disk. If it differs from the first-turn blocks or your session memory, the text below is the contract for this turn.$drift_note Read it to the end before starting work.)
$rules_full
[/RULES RECHECK]"
    # 범위 안 conventions.md 를 이 피처가 바꿨으면 최초 턴의 [PROJECT CONVENTIONS] 블록은 옛 내용이다 — 현재 파일 전문을 다시 싣는다(세션 지문은 기준선 내용이라 그대로)
    elif conventions_drifted_from_contract; then
      worker_rules="$worker_rules

[PROJECT CONVENTIONS — current full file]
(This feature changed conventions.md. The current content below, not the first-turn [PROJECT CONVENTIONS] block, is the contract for this turn.)
$(if [ -f "$CONVENTIONS_FILE" ]; then cat "$CONVENTIONS_FILE"; else printf '(conventions.md does not exist now)'; fi)"
    fi
  else
    # 환경 변수 대입 안의 command substitution 실패는 뒤의 render_prompt 가 성공하면 묻힌다 — 먼저 별도 변수로 받아 실패를 확정한다
    worker_rules="$(load_worker_rules)" || env_error "워커 규칙 또는 필수 워커 스킬(WORKER_SKILLS) 로드 실패 — 워커를 실행하지 않음"
  fi
  # ---------- 참조 블록 전달: 이 세션에 이미 전달된 것이 확인된 블록(key·sha 같음)만 생략한다 ----------
  # 확인 집합(_WORKER_REFERENCE_KNOWN, [{key,sha}], 미설정 = 모름)은 규칙·문맥 사슬과 같은 프로세스 메모리다(새 상태 파일 없음).
  # fresh 최초 턴·러너 재실행 뒤 첫 턴·사슬 단절(세대 변경·압축 관측)·사슬 없음이면 후보 전체를 싣는다.
  local ref_omit='[]' ref_known='[]' ref_reason ref_known_after
  ref_blocks="$(reference_blocks_json "$unit_id")" || env_error "REFERENCE CODE 로드 실패"
  if [ "$resumed_turn" -eq 1 ] && [ "$rules_boundary" != first ] && [ -z "$chain_break" ] && [ -n "${_WORKER_REFERENCE_KNOWN+x}" ]; then ref_known="$_WORKER_REFERENCE_KNOWN"; fi
  if [ "$(jq -r '.candidates' <<< "$ref_blocks")" = 0 ]; then ref_reason="후보 없음"
  elif [ "$resumed_turn" -eq 0 ]; then ref_reason="fresh 세션 최초 턴"
  elif [ "$rules_boundary" = first ]; then ref_reason="확인 집합 없음 — $rules_recheck"
  elif [ -n "$chain_break" ]; then ref_reason="사슬 단절 — $chain_break_reason"
  elif [ -z "${_WORKER_REFERENCE_KNOWN+x}" ]; then ref_reason="확인 집합 없음 — 이 프로세스의 사슬 없음"
  else
    ref_omit="$(jq -c --argjson k "$ref_known" '[.blocks[] | {key, sha} | select(. as $b | any($k[]; .key == $b.key and .sha == $b.sha))]' <<< "$ref_blocks")" \
      || env_error "참조 블록 생략 집합 계산 실패"
    ref_reason="확인 집합 대비 생략 $(jq 'length' <<< "$ref_omit")개"
  fi
  reference_code="$(reference_code_render "$ref_blocks" "$ref_omit")" || env_error "REFERENCE CODE 로드 실패"
  ref_known_after="$(jq -c --argjson k "$ref_known" 'reduce (.blocks[] | {key, sha}) as $b ($k;
      if any(.[]; .key == $b.key) then map(if .key == $b.key then $b else . end) else . + [$b] end)' <<< "$ref_blocks")" \
    || env_error "참조 블록 확인 집합 계산 실패"
  # 전달 범위를 로그에 남긴다(비용 점검·회귀 근거): full = 규칙 원문 전체, short = 필수 불변식 재명시(+ conventions drift 블록)
  local rules_mode="short — 같은 작업 단위의 후속 턴"
  if [ "$resumed_turn" -eq 0 ]; then rules_mode="full — fresh 세션 최초 턴"; elif [ -n "$rules_recheck" ]; then rules_mode="full — $rules_recheck"; fi
  log "워커 규칙 전달${unit_id:+ (unit $unit_id)} [$tag]: $rules_mode, $(printf '%s' "$worker_rules" | wc -c | tr -d ' ') bytes"
  # ---------- 문맥 전달 모드(unit 호출): full = 파일 전문의 compact JSON(설계 4.12) / same = 같은 작업 단위에서 직전 턴과 같은 문맥(식별·경로만) / delta = 새 unit 에서 사슬 snapshot 대비 변화분 ----------
  # same·delta 는 이 프로세스가 직전 호출을 준비했거나 native 결과를 수용해 세운 사슬 snapshot(_WORKER_CONTEXT_SNAPSHOT)이 있을 때만이다. 근거가 없으면 full.
  local impl_context="" context_mode=none context_reason="" context_text="" context_compact="" context_sha="" context_base_sha="" context_delta=""
  if [ -n "$unit_dir" ]; then
    context_text="$(cat "$IMPL_CONTEXT_FILE")" || env_error "implementation-context.json 읽기 실패"
    context_compact="$(impl_context_compact "$IMPL_CONTEXT_FILE")" || env_error "implementation-context.json 을 compact JSON 으로 보낼 수 없다(단일 객체·중복 key 없음·정수 절댓값 < 2^53 검증 실패, $IMPL_CONTEXT_FILE) — 워커를 부르지 않았다"
    context_sha="$(printf '%s' "$context_text" | sha256_stdin)"
    context_mode=full
    if [ "$resumed_turn" -eq 0 ]; then context_reason="fresh 세션 최초 턴"
    elif [ "$rules_boundary" = first ]; then context_reason="$rules_recheck"
    elif [ -n "$chain_break" ]; then context_reason="$chain_break_reason"
    elif [ -z "${_WORKER_CONTEXT_SNAPSHOT:-}" ]; then context_reason="문맥 사슬 없음"
    elif [ "$rules_boundary" = unit ]; then
      if context_delta="$(impl_context_delta "$_WORKER_CONTEXT_SNAPSHOT" 2>&1)"; then
        context_mode=delta; context_reason="새 작업 단위 — 문맥 사슬 snapshot 대비 변화분"
        context_base_sha="$(printf '%s' "$context_delta" | jq -r '.base_sha')"
      else
        context_reason="delta 검증 실패: $(printf '%s' "$context_delta" | tail -1)"
      fi
    elif [ "$(printf '%s' "$_WORKER_CONTEXT_SNAPSHOT" | sha256_stdin)" = "$context_sha" ]; then
      context_mode=same; context_reason="같은 작업 단위 — 직전 턴에 전달한 문맥과 같음"
    else
      context_reason="같은 작업 단위 안에서 문맥 파일이 바뀜"
    fi
    case "$context_mode" in
      full) impl_context="$context_compact";;
      same) impl_context="[CONTEXT OMITTED — same as previous turn] snapshot ${context_sha:0:12}
The implementation context is identical to what the previous worker turn of this work unit received, so it is not resent. Source: $IMPL_CONTEXT_FILE. If you do not remember the content or are unsure, reread this file.";;
      delta) impl_context="$(printf '%s' "$context_delta" | jq -r --arg f "$IMPL_CONTEXT_FILE" '
"[CONTEXT DELTA] base \(.base_sha[0:12]) (context already delivered in this session) → target \(.target_sha[0:12]), newly completed units: \(.added_units | join(", "))
Applying the updates below to base in unit order (within each update remove → upsert; the same kind·subject is replaced in place) yields the source \($f). If you do not remember base or are unsure, reread the source.
\(.updates | tojson)"')" || env_error "문맥 변화분 블록 구성 실패";;
    esac
    if [ "$context_mode" = same ] || [ "$context_mode" = delta ]; then
      local candidate_bytes full_bytes
      candidate_bytes="$(printf '%s' "$impl_context" | LC_ALL=C wc -c | tr -d ' ')"
      full_bytes="$(printf '%s' "$context_compact" | LC_ALL=C wc -c | tr -d ' ')"
      if [ "$candidate_bytes" -ge "$full_bytes" ]; then
        context_reason="$context_reason — 후보($context_mode $candidate_bytes bytes)가 전문($full_bytes bytes)보다 작지 않아 전문"
        context_mode=full; impl_context="$context_compact"; context_base_sha=""
      fi
    fi
    log "워커 문맥 전달 (unit $unit_id) [$tag]: $context_mode — $context_reason, $(printf '%s' "$impl_context" | wc -c | tr -d ' ') bytes"
  elif [ "$resumed_turn" -eq 0 ]; then
    # unit 밖 후속 호출(worker-fix·worker-check-fix·worker-review-gap)이 fresh 세션이면(후속 경계 교체 뒤 등) 문맥 블록 전문을 싣는다. 세션을 잇는 호출은 빈 문자열이다
    context_text="$(cat "$IMPL_CONTEXT_FILE")" || env_error "implementation-context.json 읽기 실패"
    context_compact="$(impl_context_compact "$IMPL_CONTEXT_FILE")" || env_error "implementation-context.json 을 compact JSON 으로 보낼 수 없다(단일 객체·중복 key 없음·정수 절댓값 < 2^53 검증 실패, $IMPL_CONTEXT_FILE) — 워커를 부르지 않았다"
    context_mode=full; context_reason="fresh 세션 최초 턴(후속 단계)"
    impl_context="[IMPLEMENTATION CONTEXT]
$context_compact
[/IMPLEMENTATION CONTEXT]
The block above (same as $IMPL_CONTEXT_FILE) is a compressed index of the implementation context the implementation units fixed in actual code — it is NOT a source of truth. The judgment priority is the contract (design · implementation · approach sections) > current code > this block, and you MUST still check the actual code even when the block exists."
    log "워커 문맥 전달 [$tag]: $context_mode — $context_reason, $(printf '%s' "$impl_context" | wc -c | tr -d ' ') bytes"
  fi
  # ---------- 검사 계획(check plan — scripts/fast-check.sh): 이 턴 뒤에 하네스가 돌릴 결정론적 검사를 워커가 코드를 쓰기 전에 알게 한다 ----------
  # 설정과 작업 트리만으로 만든다(검사 명령·모델 호출 0회). 검사·안내 문서가 전부 미설정이면 파일도 프롬프트 블록도 없다(종전 프롬프트 그대로).
  # CHECK_GUIDE_FILE 이 틀렸으면 여기서 멈춘다 — 모델 호출 전이다. 전달 범위는 규칙 재전달과 같은 경계를 쓴다(새 상태 파일 없음):
  #   full  = fresh 세션 최초 턴 · 규칙 재전달 경계(러너 재실행 뒤 첫 턴·작업 단위 변경·압축 관측) · unit 구현 턴 · 직전 계획에서 지문이 바뀜
  #   short = 같은 작업 단위의 후속 턴(경로·지문·변경 없음만)
  # 블록은 ${CHECK_PLAN} 자리가 있는 템플릿(worker-unit.md · worker-unit-fix.md · worker-implement.md)에만 들어간다. unit 수정 턴은 보통 short 한 줄(경로·변경 없음)이고,
  # 계획 지문이 바뀌었거나 규칙 재전달 경계면 전문이다. check-fix 템플릿은 계획 파일 경로를 고정 문장으로 가리킨다.
  # 러너 밖(tests/worker-regression.sh — fast-check.sh 를 읽지 않는다)에서는 이 구간이 통째로 빠진다.
  local check_plan="" check_plan_mode=""
  if declare -F check_plan_prepare >/dev/null; then
    check_plan_prepare "$check_plan_file" "$unit_id" "$unit_dir" \
      || env_error "검사 계획(check plan)을 만들 수 없다 — ${CHECK_PLAN_ERROR:-원인 불명}. 워커를 부르지 않았다(모델·검사 명령 호출 0회)"
    if [ "$CHECK_PLAN_STATUS" = enabled ]; then
      check_plan_mode=short
      if [ "$resumed_turn" -eq 0 ] || [ -n "$rules_recheck" ] || [ "$tag" = worker ] || [ "$CHECK_PLAN_CHANGED" = 1 ]; then check_plan_mode=full; fi
      if grep -qF '${CHECK_PLAN}' "$SKILL_DIR/prompts/$prompt_file"; then
        check_plan="$(check_plan_prompt_block "$check_plan_file" "$check_plan_mode")" || env_error "검사 계획 프롬프트 블록 구성 실패: $check_plan_file"
      fi
      log "검사 계획${unit_id:+ (unit $unit_id)} [$tag]: $check_plan_file (지문 ${CHECK_PLAN_FP:0:12}$([ "$CHECK_PLAN_CHANGED" != 1 ] || printf ', 직전 계획에서 바뀜')) — 프롬프트 전달 ${check_plan:+$check_plan_mode, }$(printf '%s' "$check_plan" | wc -c | tr -d ' ') bytes"
    fi
  fi
  _WORKER_RULES_EPOCH="$rules_epoch"; _WORKER_RULES_GEN="$journal_gen"; _WORKER_COMPACTION_SEEN=0
  # REVIEW_FILE / GAP_CONTEXT 는 review-gap 호출(worker-review-gap.md)에서 호출자가 채운다. [Modified] unit 워커 턴(worker-unit.md)에서는
  # 이 unit 의 해결된 미결정(doc-gap-resume.json ↔ 원장 USER_DECISION, gap key 연결)만 GAP_CONTEXT 로 들어가고 그 외(정상 최초 호출)는 빈 문자열이다.
  local unit_turn="" changed_contract="" uc_rc=0
  if [ -n "$unit_dir" ]; then
    rm -f "$unit_dir/resolved-gaps.json"
    if [ "$tag" = worker ]; then
      # [UNIT TURN]/[CHANGED CONTRACT]: 이 턴이 최초인지 재개인지, 기준 계약 대비 무엇이 바뀌었는지를 러너 상태(이전 CLI 시작 흔적·계약 스냅샷)와
      # 실제 diff 로 준다 — 세션 기억이나 [RESOLVED GAPS] 의 비어 있음으로 추론하게 두지 않는다. doc-gap-resume.json 이 archive 된 뒤의 재개도 여기서 잡힌다.
      unit_contract_prepare_turn "$unit_id" "$unit_dir" || uc_rc=$?
      case "$uc_rc" in
        0) ;;
        1) stop_need_user UNIT_CONTRACT_IMPACT_REQUIRED "unit $unit_id: references 를 현재 문서에서 해석할 수 없다 — $UC_WHY. '영향 없음'으로 넘어가지 않고 워커를 부르지 않았다. heading 을 복구하거나 references 를 정확한 절로 고친 뒤 재실행";;
        2) stop_need_user UNIT_CONTRACT_IMPACT_REQUIRED "unit $unit_id: 이전 워커 호출 흔적은 있는데 계약 스냅샷이 없다(이 기능 이전의 산출물) — 최초 실행으로 오판하지 않는다. 그대로 재실행하면 러너가 워커 호출 전(모델 0회)에 확정 대상 지문을 $WORK_DIR/unit-contract-impact.request.json 과 중단 사유로 내준다 — 그 값을 넣어 $UNIT_CONTRACT_IMPACT_FILE 에 {\"version\":2,\"target_fingerprint\":\"<내준 값>\",\"affected_units\":[…],\"unaffected_units\":[…]} 로 이 unit 을 확정(unaffected = 현재 문서가 첫 시도 당시와 같음 / affected = 달라졌을 수 있음 — 현재 계약 전체를 다시 대조)한 뒤 다시 실행";;
        *) env_error "unit $unit_id: 계약 스냅샷·변경 diff 기록 실패";;
      esac
      unit_turn="$UNIT_TURN_BLOCK"; changed_contract="$UNIT_CHANGED_CONTRACT_BLOCK"
      log "unit $unit_id: $(printf '%s' "$unit_turn" | head -1) / 변경 계약: $([ "$changed_contract" = none ] && echo none || echo "$unit_dir/changed-contract.diff ($(wc -l < "$unit_dir/changed-contract.diff" | tr -d ' ') 줄)")"
      resolved_gaps="$(unit_resolved_gaps_json "$unit_id")" || env_error "unit $unit_id: 해결된 미결정 컨텍스트 구성 실패"
      if [ -n "$resolved_gaps" ]; then
        # [Added] 재개 턴은 체크포인트가 기록한 source tree 에서만 시작한다 — 가드 파일(resolved-gap-repeated.json)의 존재와 무관하게,
        # 반복 턴(또는 다른 무엇)이 남긴 source 변경이 있으면 모델 호출 0회로 멈춘다. 가드 파일만 지우고 코드를 되돌리지 않는 우회를 막는다.
        # 판정 근거는 doc-gap-resume.json 의 source_tree(WAITING_USER 단계의 같은 검사와 동일 계약, DOC_GAP_SOURCE_CHANGED).
        doc_gap_source_unchanged \
          || stop_need_user DOC_GAP_SOURCE_CHANGED "unit $unit_id 재개 워커 턴 직전 source worktree 가 체크포인트 tree($(doc_gap_field '.source_tree'))와 다르다(현재 $(snapshot_worktree_tree)) — 직전 턴(반복 미결정 등)의 변경이 남아 있으면 확인한 뒤 그 tree 로 명시적으로 되돌리고 재실행, 변경을 유지하려면 doc-gap-resume.json 을 치우고 재실행. 자동 restore·자동 재호출 없음"
        printf '%s\n' "$resolved_gaps" > "$unit_dir/resolved-gaps.json"
        gap_context="$(unit_resolved_gap_context "$resolved_gaps")"
        log "unit $unit_id: 해결된 미결정 $(printf '%s' "$resolved_gaps" | jq 'length')건을 재개 프롬프트에 전달 ($(printf '%s' "$resolved_gaps" | jq -r '[.[].key] | join(",")'))"
      fi
    fi
  fi
  # unit 계약(설계 4.12): unit 레코드 + closure + 결속 결정은 TOON 한 번([UNIT CONTRACT]), 파생 범위는 compact JSON([UNIT SCOPE]) — 같은 계약을 JSON 으로 다시 싣지 않는다
  if [ -n "$unit_dir" ]; then
    unit_contract="$(contract_unit_payload "$unit_id")" || env_error "unit $unit_id: [UNIT CONTRACT] payload 를 만들 수 없다(정본 $CONTRACT_FILE) — 워커를 부르지 않았다"
    unit_contract="[UNIT CONTRACT]
$unit_contract
[/UNIT CONTRACT]"
    unit_scope_block="[UNIT SCOPE] $(jq -c '.scope' "$unit_dir/unit.json")" || env_error "unit $unit_id: [UNIT SCOPE] 구성 실패"
  else
    # unit 없는 워커 턴(verify 수정·검사 수정·리뷰 gap): 전체 IMPL 계약 + scope=design·impl 결정 TOON 한 번([FEATURE CONTRACT], 설계 4.12)
    feature_contract="$(contract_feature_payload worker-feature)" || env_error "[FEATURE CONTRACT] payload 를 만들 수 없다(정본 $CONTRACT_FILE) — 워커를 부르지 않았다"
    feature_contract="[FEATURE CONTRACT]
$feature_contract
[/FEATURE CONTRACT]"
  fi
  prompt="$(WORKER_RULES="$worker_rules" REFERENCE_CODE="$reference_code" WORK_DIR="$WORK_DIR" TEST_CMD="$TEST_CMD" TEST_LOG="${TEST_LOG:-}" \
    UNIT_CONTRACT="$unit_contract" UNIT_SCOPE="$unit_scope_block" FEATURE_CONTRACT="$feature_contract" UNIT_ID="$unit_id" IMPL_CONTEXT="$impl_context" REVIEW_FILE="${REVIEW_FILE:-}" GAP_CONTEXT="$gap_context" \
    UNIT_TURN="$unit_turn" CHANGED_CONTRACT="$changed_contract" CHECK_PLAN="$check_plan" \
    render_prompt "$SKILL_DIR/prompts/$prompt_file" '${WORKER_RULES} ${REFERENCE_CODE} ${WORK_DIR} ${TEST_CMD} ${TEST_LOG} ${UNIT_CONTRACT} ${UNIT_SCOPE} ${FEATURE_CONTRACT} ${UNIT_ID} ${IMPL_CONTEXT} ${REVIEW_FILE} ${GAP_CONTEXT} ${UNIT_TURN} ${CHANGED_CONTRACT} ${CHECK_PLAN}')" \
    || env_error "워커 프롬프트 렌더링 실패"
  # 전달 기록(delivery): 이 호출의 식별·재호출 사유와 블록별 전달 모드·bytes(계약 TOON 블록은 contract — 블록이 없으면 생략) — usage 행에만 남고 프롬프트 원문은 복사하지 않는다(bytes 는 토큰이 아니다).
  # 참조 블록은 본문을 뺀 메타데이터만 인자로 넘긴다(인자 크기 한도).
  local ref_meta
  ref_meta="$(jq -c 'del(.blocks[].text)' <<< "$ref_blocks")" || env_error "참조 블록 메타데이터 계산 실패"
  delivery="$(jq -nc --arg stage "$tag" --arg site "$(if [ -n "$unit_dir" ]; then printf unit; else printf '%s' "${NATIVE_WORKER_SITE:-feature}"; fi)" \
    --arg unit "$unit_id" --arg gen "$journal_gen" --arg cr "${WORKER_CALL_REASON:-}" --arg tr "${TEST_RETRIES:-}" \
    --arg rmode "${rules_mode%% —*}" --arg rreason "$rules_mode" --argjson rb "$(printf '%s' "$worker_rules" | LC_ALL=C wc -c | tr -d ' ')" \
    --arg cm "$context_mode" --arg crs "$context_reason" --argjson cb "$(printf '%s' "$impl_context" | LC_ALL=C wc -c | tr -d ' ')" \
    --arg cs "$context_sha" --arg cbs "$context_base_sha" \
    --argjson refb "$(printf '%s' "$reference_code" | LC_ALL=C wc -c | tr -d ' ')" --arg refj "$ref_meta" \
    --arg refr "$ref_reason" --argjson refo "$ref_omit" --argjson refk "$ref_known_after" \
    --arg cpm "$(if [ -n "$check_plan" ]; then printf '%s' "$check_plan_mode"; else printf none; fi)" --argjson cpb "$(printf '%s' "$check_plan" | LC_ALL=C wc -c | tr -d ' ')" \
    --arg ctk "$(if [ -n "$unit_dir" ]; then printf unit; else printf feature; fi)" --argjson ctb "$(printf '%s' "$unit_contract$feature_contract" | LC_ALL=C wc -c | tr -d ' ')" \
    --argjson pb "$(printf '%s' "$prompt" | LC_ALL=C wc -c | tr -d ' ')" '
    def nn: if . == "" then null else . end;
    (($stage | capture("^(test-fix|check-fix)-(?<n>[0-9]+)$")) // null) as $m
    | (if $site == "unit" then (if $stage == "worker" then "unit_implement" elif ($stage | startswith("test-fix-")) then "unit_test_fix" else null end)
       elif ($stage | startswith("check-fix-")) then "check_fix"
       elif $stage == "review-gap" then "review_gap"
       elif $site == "verify-fix" then (if $cr == "verify_fix_test" or $cr == "verify_fix_risk" then $cr else null end)
       else null end) as $reason
    | {call:{stage:$stage, site:$site, unit_id:($unit | nn), generation:(if ($gen | test("^[0-9]+$")) then ($gen | tonumber) else null end), reason:$reason,
             attempt:(if $m != null then ($m.n | tonumber) elif $reason == "unit_implement" or $reason == "review_gap" then 1
                      elif $site == "verify-fix" then (if ($tr | test("^[0-9]+$")) then ($tr | tonumber) else null end) else null end),
             native_resume_pass:false},
       rules:{mode:$rmode, reason:$rreason, bytes:$rb},
       context:{mode:$cm, reason:($crs | nn), bytes:$cb, snapshot_sha:($cs | nn), base_sha:(if $cm == "delta" then ($cbs | nn) else null end)},
       reference:({mode:(($refj | fromjson) as $r | ($r.blocks | length) as $n
                         | if $n == 0 then "none" elif ($refo | length) == 0 then "full" elif ($refo | length) == $n then "omitted" else "partial" end),
                   bytes:$refb, reason:$refr, omitted:($refo | length),
                   omitted_bytes:(($refj | fromjson) as $r | [$r.blocks[] | select(. as $b | any($refo[]; .key == $b.key and .sha == $b.sha)) | .bytes] | add // 0),
                   known_after:$refk} + (if $refj == "" then {candidates:null, blocks:null, truncated:null, overflow:null, missing:null, dedup_bytes:null, archive:null, block_keys:null}
         else ($refj | fromjson) as $r | {candidates:$r.candidates, blocks:($r.blocks | length), truncated:$r.truncated, overflow:($r.overflow | length),
           missing:($r.missing | length), dedup_bytes:$r.dedup_bytes, archive:$r.archive, block_keys:[$r.blocks[] | {key, sha}]} end)),
       check_plan:{mode:$cpm, bytes:$cpb},
       prompt_bytes:$pb}
    + (if $ctb > 0 then {contract:{format:"toon", block:$ctk, bytes:$ctb}} else {} end)')" || env_error "워커 전달 기록(delivery) 구성 실패"
  # 문맥 사슬 갱신: 이 호출이 Agent 에게 남기는 문맥 — unit 호출과 문맥 블록을 실은 unit 밖 fresh 호출은 지금 파일 내용(그 밖엔 그대로)
  if [ -n "$unit_dir" ] || [ "$resumed_turn" -eq 0 ]; then _WORKER_CONTEXT_SNAPSHOT="$context_text"; fi
  _WORKER_REFERENCE_KNOWN="$ref_known_after"
  stamp="$(date '+%Y%m%d-%H%M%S')"; raw="$out_dir/$tag-$stamp.log"
  mkdir -p "$out_dir"
  rm -f "$result"
  index_before="$(compute_index_fingerprint)" || env_error "워커 호출 전 git index 지문 계산 실패"
  scope_hash_before="$(feature_scope_hash)"
  [ -z "$unit_dir" ] || units_hash_before="$(units_manifest_hash)"
  contract_guard_before="$(contract_guard_snapshot)"
  # 소유권 기준선은 호출 전에 확정해 사후 판정에 그대로 넘긴다 — 파일은 워커가 쓸 수 있는 .agent-work 안에 있다
  baseline_before="$(read_worker_baseline_tree)" || env_error "worker-baseline.tree 가 유효한 tree 를 가리키지 않음"
  [ -n "$baseline_before" ] || log "[WARN] worker-baseline.tree 없음 — new_file_roots 아래는 신규 생성(A)만 허용하는 규칙으로 검사"
  before_tree="$(snapshot_worktree_tree)" || env_error "워커 호출 전 tree 스냅샷 실패"
  printf '%s\n' "$before_tree" > "$tree_prefix-before.tree"
  # native 로 라우팅되면 아래 run_edit_role 이 요청을 발행하고 exit 42 로 나간다 — 호출 전 상태를 요청에 실어 재실행 pass 가 복원하게 한다(다른 backend 에서는 no-op).
  native_pre_begin WORKER && native_pre_put stamp "$stamp" && native_pre_put raw "$raw" && native_pre_put index_before "$index_before" \
    && native_pre_put scope_hash_before "$scope_hash_before" && native_pre_put units_hash_before "$units_hash_before" && native_pre_put contract_guard_before "$contract_guard_before" \
    && native_pre_put baseline_before "$baseline_before" && native_pre_put before_tree "$before_tree" && native_pre_put resolved_gaps "$resolved_gaps" \
    && native_pre_put doc_gap_review "${DOC_GAP_REVIEW:-}" && native_pre_put delivery "$delivery" || env_error "워커 호출 전 상태 기록 실패(native 요청)"
  else
    # 재실행 pass: 호출 전 구간을 건너뛰고 요청에 저장된 값으로 복원한다. 프롬프트는 다시 조립하지 않는다(요청의 payload 가 Agent 가 받은 원문이다).
    stamp="$(native_pre_get stamp)" && raw="$(native_pre_get raw)" && index_before="$(native_pre_get index_before)" \
      && scope_hash_before="$(native_pre_get scope_hash_before)" && units_hash_before="$(native_pre_get units_hash_before)" && contract_guard_before="$(native_pre_get contract_guard_before)" \
      && baseline_before="$(native_pre_get baseline_before)" && before_tree="$(native_pre_get before_tree)" && resolved_gaps="$(native_pre_get resolved_gaps)" \
      && DOC_GAP_REVIEW="$(native_pre_get doc_gap_review)" \
      || env_error "워커 native 요청에 호출 전 상태가 없음: $(native_request_file) — 요청을 손으로 고치지 않는다"
    # 전달 기록은 요청 발행 때 잰 값이다(옛 요청에는 없다 — 빈 값으로 진행). 재실행 pass 표식만 바꾸고 요청 파일은 다시 쓰지 않는다.
    delivery="$(native_pre_get delivery 2>/dev/null | jq -c '.call.native_resume_pass = true' 2>/dev/null)" || delivery=""
    [ -n "$before_tree" ] && [ "$(cat "$tree_prefix-before.tree" 2>/dev/null)" = "$before_tree" ] \
      || env_error "워커 native 요청의 호출 전 tree($before_tree)와 $tree_prefix-before.tree 가 다르다 — 재실행 pass 의 기준을 확정할 수 없다(자동 복구 없음)"
    prompt=""
    log "워커${unit_id:+ (unit $unit_id)} [$tag]: native 요청 재실행 pass — 호출 전 상태를 요청($(native_request_field '.request_id'), state $(native_request_field '.state'))에서 복원(호출 전 tree $before_tree)"
  fi
  # native: 요청 발행 때와 수용 직전(재실행 pass)에 불변 입력 지문을 같은 함수로 계산한다 — 워커가 도는 동안 계약 정본·원장·conventions 등이 바뀌었으면
  # 브리지가 NATIVE_STALE_REQUEST 로 불수용한다(옛 계약에 대한 결과). 다른 backend 는 이 값을 쓰지 않는다.
  # native usage 행의 워커 표식(브리지 native_log_usage 가 읽는다): unit id(unit 밖 호출은 빈 값)와 저널 세대. 저널을 읽지 못하면 세대는 빈 값(표식 없는 행 — 호출은 실패시키지 않는다).
  NATIVE_INPUT_FP=""; NATIVE_USAGE_UNIT_ID=""; NATIVE_USAGE_WORKER_GENERATION=""
  if [ "$(role_backend WORKER)" = claude_native ]; then
    NATIVE_INPUT_FP="$(worker_native_input_fingerprint "$unit_dir")" || env_error "워커 native 요청의 입력 지문 계산 실패"
    NATIVE_USAGE_UNIT_ID="$unit_id"
    NATIVE_USAGE_WORKER_GENERATION="$(worker_journal_generation)"
  fi
  set +e
  # 워커 CLI 는 WORKER_MODEL 로 라우팅. 프롬프트에 conventions·core_rules 가 이미 있으므로 conventions 는 "".
  USAGE_DELIVERY_JSON="$delivery"
  run_edit_role WORKER "$session" "$tag-$stamp" "$raw" "$prompt" "" "$WORKER_SCHEMA" "$result" --allowedTools "Bash"
  worker_rc=$?
  set -e
  NATIVE_INPUT_FP=""; NATIVE_USAGE_UNIT_ID=""; NATIVE_USAGE_WORKER_GENERATION=""; USAGE_DELIVERY_JSON=""
  # [Added] CLI 의 실제 종료 코드와 claude result 판정 진단은 따로 보존한다 — result 가 유일하지 않으면 worker_rc 는 실패지만 cli_rc 는 CLI 값 그대로다
  local cli_rc="${RUN_EDIT_ROLE_CLI_RC:-$worker_rc}" result_diag="${RUN_EDIT_ROLE_RESULT_DIAG:-}"
  # 세션 교체 판단이 '이 unit 의 이 호출' usage 행만 보도록 label 을 남긴다(usage.jsonl 의 마지막 WORKER 행 = 이전 unit 일 수 있다)
  [ -z "$unit_dir" ] || printf '%s\n' "$tag-$stamp" > "$unit_dir/last-usage-label"
  # 후속 경계 교체 판단(worker_rotation_followup_boundary — claude CLI·codex)은 unit 밖 호출을 포함한 마지막 워커 호출의 행을 본다
  printf '%s\n' "$tag-$stamp" > "$WORK_DIR/last-worker-usage-label"
  # [Added: GOAL-44] 이 호출 중 컨텍스트가 압축됐으면 다음 워커 턴(같은 러너 실행)에서 규칙 원문을 다시 싣는다
  if worker_log_shows_compaction "$raw"; then
    _WORKER_COMPACTION_SEEN=1
    log "워커 호출 $tag-$stamp 에서 컨텍스트 압축 관측 — 다음 워커 턴에 규칙 원문 재전달$([ ! -f "$raw.capture.json" ] || printf ' (캡처의 compaction_observed=%s)' "$(jq -c '.compaction_observed' "$raw.capture.json" 2>/dev/null || printf '읽기 실패')")"
  fi
  # codex resume marker 는 "호출이 스레드에 도달했는지 모른다"를 막는 장치다 — CLI 가 반환된 지금은 그 불확실성이 해소됐다.
  # 결과를 수용할지는 아래 게이트·가드(index·manifest·기준선·write-set·결과 계약·worker-outcome)가 따로 판정하고,
  # 게이트 중단 뒤 사용자가 복구하고 재실행하는 재호출은 같은 스레드에 보내는 '의도된 새 턴'이다 — marker 로 막지 않는다.
  # (호출 도중 프로세스가 죽으면 marker 가 남아 codex_session_begin 이 모델 0회로 멈춘다 — 그 계약은 그대로다.)
  # 지우는 것은 '이번 호출이 쓴' marker 뿐이다. 다음 두 경우는 불확실성이 해소되지 않았으므로 남긴다:
  #   · marker 의 invocation_id 가 이번 호출과 다르다 — 이전 호출의 marker 때문에 codex_session_begin 이 CLI 를 부르지 않고 거부했다(SESSION_RESUME_UNCERTAIN).
  #     여기서 지우면 사람이 중복 전송 여부를 확인하기도 전에 다음 재실행이 같은 스레드에 프롬프트를 보낸다.
  #   · 이번 resume 의 이벤트 thread id 가 원장과 다르다 — run_edit_role 이 결과를 불수용했다(어느 스레드에 도달했는지 모른다).
  # resume marker 는 codex exec(legacy_exec) 어댑터의 장치다. Codex App Server backend 는 marker 를 쓰지 않고 호출 기록(.session-<key>.codex-turn.json)의
  # 상태로 같은 불확실성을 판정한다(scripts/codex-app-server.sh) — 그 기록은 여기서 건드리지 않는다.
  if [ "$(role_backend WORKER)" = codex_cli ]; then
    local resume_marker; resume_marker="$(codex_resume_marker "$FEATURE_WORKER_SESSION")"
    if [ -f "$resume_marker" ] && [ -n "${RUN_EDIT_ROLE_INVOCATION_ID:-}" ] \
      && [ "$(jq -r '.invocation_id // ""' "$resume_marker" 2>/dev/null)" = "$RUN_EDIT_ROLE_INVOCATION_ID" ] \
      && codex_session_check_resumed "$FEATURE_WORKER_SESSION" "$raw.events.jsonl"; then
      rm -f "$resume_marker"
    fi
  fi
  # 기준선 변경은 다른 사후 조건보다 먼저 '기록'만 한다 — index·manifest 검사가 앞서 종료하면 가드가 남지 않아
  # 사용자가 보고된 문제만 고치고 재실행할 때 변조된 기준선이 새 기준선으로 읽힌다. 종료 우선순위(index → manifest → 기준선)는 그대로.
  local baseline_changed=0
  baseline_after=""; [ -f "$WORK_DIR/worker-baseline.tree" ] && baseline_after="$(cat "$WORK_DIR/worker-baseline.tree")"
  if [ "$baseline_after" != "$baseline_before" ]; then
    record_baseline_guard "$baseline_before" "$baseline_after" worker || env_error "worker-baseline 가드 기록 실패"
    baseline_changed=1
  fi
  # 사후 조건을 CLI 성공 여부보다 먼저 본다 — 워커는 작업 트리만 바꿀 수 있고, index 가 바뀌었으면
  # (worker_guard 정규식을 우회한 git add 등) 실패한 실행이라도 복구하지 않고 그 사실부터 보고한다
  index_after="$(compute_index_fingerprint)" || env_error "워커 호출 후 git index 지문 계산 실패"
  [ "$index_after" = "$index_before" ] \
    || env_error "워커가 git index 를 변경함 — 자동 복구하지 않음. git status 로 확인 후 재실행"
  # manifest 불변 검사: 워커가 원본이나 lock 을 고쳐 범위를 넓히면 write-set 검사가 무력화된다 — CLI 성공 여부보다 먼저 본다
  scope_hash_after="$(feature_scope_hash)"
  [ "$scope_hash_after" = "$scope_hash_before" ] \
    || stop_need_user SCOPE_MANIFEST_CHANGED "워커 호출 중 feature-scope.json 또는 feature-scope.lock.json 이 바뀜 — 자동 복구하지 않음. 원본과 lock 을 확인하고, 의도한 범위 변경이면 lock 을 지운 뒤 재실행(impl 재합의)"
  # units manifest 불변 검사(unit 호출): 워커가 원본이나 lock 을 고쳐 unit 범위·순서를 바꾸면 이후 unit 검사가 무력화된다
  if [ -n "$unit_dir" ] && [ "$(units_manifest_hash)" != "$units_hash_before" ]; then
    stop_need_user UNITS_MANIFEST_CHANGED "unit $unit_id 호출 중 implementation-units.json 또는 implementation-units.lock.json 이 바뀜 — 자동 복구하지 않음. 원본과 lock 을 확인하고, 의도한 분할 변경이면 lock 을 지운 뒤 재실행(impl 재합의 후 새 lock 확정)"
  fi
  # G3: 워커는 계약 정본도 사용자 결정 원장도 바꿀 수 없다 — 호출 전후 sha 가 다르면 수용하지 않는다(자동 복구 없음)
  [ "$(contract_guard_snapshot)" = "$contract_guard_before" ] \
    || stop_need_user CONTRACT_TAMPERED "워커${unit_id:+ (unit $unit_id)} 호출 중 계약 정본($CONTRACT_FILE) 또는 사용자 결정 원장($DECISIONS_JOURNAL)이 바뀜(전: $contract_guard_before / 후: $(contract_guard_snapshot)) — 자동 복구하지 않음. 정본·원장을 호출 전 바이트로 되돌린 뒤 재실행(계약 변경은 오케스트레이터 초안 수용으로만 한다)"
  # write-set 검사: 호출 전후 tree 사이 변경이 feature-scope.json 범위를 벗어나면 자동 원복 없이 보존하고 중단.
  # (같은 working tree 의 다른 세션 변경도 여기 잡힐 수 있다 — 그래서 원복하지 않고 사람이 본다)
  after_tree="$(snapshot_worktree_tree)" || env_error "워커 호출 후 tree 스냅샷 실패"
  printf '%s\n' "$after_tree" > "$tree_prefix-after.tree"
  # 기준선 불변 검사: 워커가 worker-baseline.tree 를 바꾸면(예: 빈 tree) roots 아래 기존 파일이 전부 '피처가 만든 것'으로 보인다 (가드는 위에서 이미 기록)
  [ "$baseline_changed" -eq 0 ] \
    || stop_need_user SCOPE_BASELINE_CHANGED "워커 호출 중 worker-baseline.tree 가 변경됨(전: ${baseline_before:-없음} / 후: ${baseline_after:-없음}) — 자동 복구하지 않음. 파일을 원래 값으로 되돌리고 워커 변경을 확인한 뒤 재실행"
  violations="$(feature_scope_violations "$before_tree" "$after_tree" "$baseline_before")"
  if [ -n "$violations" ]; then
    log "[SCOPE_VIOLATION] 워커 호출 중 범위 밖 경로 변경 — 자동 원복하지 않음:"; printf '  %s\n' $violations
    stop_need_user SCOPE_VIOLATION "feature-scope.json 범위 밖 경로가 바뀜($(printf '%s' "$violations" | paste -sd, -)). 워커 과잉 변경이면 범위를 넓히거나 되돌릴지 사용자가 결정, 다른 세션 변경이면 보존. 자동 원복 금지"
  fi
  # unit 범위 검사: 전체 범위 안이라도 현재 unit 의 scope 밖이면 같은 규칙(같은 함수, manifest 만 unit scope)으로 위반이다 — 원복 없이 중단
  if [ -n "$unit_scope" ]; then
    violations="$(SCOPE_MANIFEST_OVERRIDE="$unit_scope" feature_scope_violations "$before_tree" "$after_tree" "$baseline_before")"
    if [ -n "$violations" ]; then
      log "[UNIT_SCOPE_VIOLATION] unit $unit_id 호출 중 unit scope 밖 경로 변경 — 자동 원복하지 않음:"; printf '  %s\n' $violations
      stop_need_user UNIT_SCOPE_VIOLATION "unit $unit_id 의 scope 밖 경로가 바뀜($(printf '%s' "$violations" | paste -sd, -)). 과잉 구현이면 되돌릴지, unit 분할이 잘못됐으면 implementation-units.json 을 고쳐 impl 재합의할지 사용자가 결정. 자동 원복 금지, 다음 unit 으로 가지 않음"
    fi
  fi
  # 리뷰 결정 기록 변조(run_edit_role 이 가드만 기록)는 위 게이트를 다 지난 뒤, 결과 판정·세션 수용 전에 멈춘다
  review_resolution_stop_if_tampered "워커 $tag"
  # ---------- CLI/result 판정 (위 index → manifest → 기준선 → write-set 게이트를 모두 지난 뒤에만) ----------
  # raw rc 는 usage.jsonl 에 그대로 남는다. 호출 직전 $result 를 지웠으므로 지금 있는 $result 는 이번 invocation 의 산출물이다.
  #   rc≠0 + 유효한 결과 JSON(worker_result_valid: parse·필드 구조·DONE/UNDECIDED 모순) → CLI 종료코드 불일치로 기록하고 재실행 없이 계속
  #   rc≠0 + 결과 없음/깨짐 + 작업 트리 변화 없음 → 기존 실행 실패(재실행해도 같은 편집이 중복될 위험이 없다)
  #   rc≠0 + 결과 없음/깨짐 + 작업 트리 변화 있음 → WORKER_OUTCOME_UNCERTAIN 으로 중단, 가드 기록, 자동 원복·자동 재호출 없음
  # [Modified: GOAL-6] 판정 순서를 "결과 유효성 → CLI rc" 로 둔다. CLI rc 가 0 이어도 결과가 스키마/의미 검증(worker_result_valid)에 실패했고 작업 트리가
  # 바뀌었으면 같은 WORKER_OUTCOME_UNCERTAIN 가드(before/after tree·invocation_id·raw 로그·원본 rc·이유)로 멈춘다 — ENV_ERROR 로만 끝나 변경이 가드 없이 남지 않게.
  # 트리 변경이 없으면 기존 실행 실패(재실행 허용). 유효 결과 + rc≠0 의 CLI_EXIT_STATUS_MISMATCH 복구는 그대로다. 자동 원복·재호출·세션 교체 없음.
  # undecided[].paths: 구조(worker_result_valid)가 맞아도 가리키는 파일이 실재하지 않고 이 피처가 만들 수 있는 곳도 아니면 지어낸 경로다 — 그 경로로 gap 을 unit 에
  # 연결하지 않는다(체크포인트를 쓰지 않고 같은 '결과 무효' 경로로 멈춘다: 트리 변경 없으면 실행 실패, 있으면 WORKER_OUTCOME_UNCERTAIN). 자동 재호출 없음.
  local worker_cli path_violations=""; worker_cli="$(role_cli WORKER)"
  if worker_result_valid "$result"; then
    path_violations="$(worker_undecided_path_violations "$result")" || env_error "undecided paths 검사 실패: $result"
  fi
  if ! worker_result_valid "$result" || [ -n "$path_violations" ]; then
    local why="${result_diag:-}"
    if [ -n "$path_violations" ]; then
      why="WORKER_UNDECIDED_PATHS_INVALID($(printf '%s' "$path_violations" | paste -sd';' -)) — undecided[].paths 는 그 미결정이 걸린 실제 저장소 상대 파일 경로여야 한다"
    elif [ -z "$why" ]; then
      if [ -s "$result" ]; then why="WORKER_RESULT_SCHEMA_INVALID"; else why="WORKER_RESULT_MISSING"; fi
    fi
    if [ "$after_tree" = "$before_tree" ]; then
      role_raw_diag_tail "$raw" >&2
      env_error "워커 실행 실패 (모델 '$WORKER_MODEL' 확인, CLI exit $cli_rc, 결과 판정: $why — 결과 $result, 원본 로그 $raw${result_diag:+.stream.jsonl})"
    fi
    record_worker_outcome_guard "$before_tree" "$after_tree" WORKER "$tag-$stamp${unit_id:+ (unit $unit_id)} [$why]" "$cli_rc" "$result" \
      "${RUN_EDIT_ROLE_INVOCATION_ID:-}" "$raw" "$why" || env_error "worker-outcome 가드 기록 실패"
    role_raw_diag_tail "$raw" >&2
    stop_need_user WORKER_OUTCOME_UNCERTAIN "워커${unit_id:+ (unit $unit_id)} $worker_cli 가 exit $cli_rc 로 끝났고 유효한 결과 JSON($result)이 없는데(결과 판정: $why, 원본 로그 $raw, invocation ${RUN_EDIT_ROLE_INVOCATION_ID:-?}) 작업 트리는 바뀜(전: $before_tree / 후: $after_tree). 완료 여부를 알 수 없으므로 같은 워커를 자동 재호출하지 않고 변경도 원복하지 않음 — 사용자가 변경을 확인한 뒤 호출 전 tree 로 명시적으로 되돌리면 재실행 시 워커가 다시 돈다(worker-outcome.guard.json)"
  fi
  if [ "$worker_rc" -ne 0 ]; then
    # CLI_EXIT_STATUS_MISMATCH 복구는 '유일하고 유효한 결과'에만(위에서 유효성이 확인된 뒤에만 여기 온다)
    log "[WARN] CLI_EXIT_STATUS_MISMATCH: WORKER $worker_cli exited $cli_rc, but current invocation produced a valid worker result ($result); continuing without replay"
    record_cli_anomaly WORKER "$worker_cli" "$tag-$stamp${unit_id:+ (unit $unit_id)}" "$cli_rc" STRUCTURED_RESULT "$result" || env_error "cli-anomalies.jsonl 기록 실패"
  fi
  jq -e '.status' "$result" >/dev/null 2>&1 || env_error "워커 결과 JSON 이 스키마와 다름: $result"
  local status; status="$(jq -r '.status' "$result")"
  local n; n="$(jq '.undecided|length' "$result")"
  if { [ "$status" = DONE ] && [ "$n" -gt 0 ]; } || { [ "$status" = UNDECIDED ] && [ "$n" -eq 0 ]; }; then
    env_error "모순된 워커 결과: status=$status / undecided=$n"
  fi
  # [Added] 반복 미결정 판정은 세션 수용보다 앞에 둔다 — 이번 턴에 해결 항목을 전달했는데 같은 질문·같은 위치(공백 trim 후 완전 일치)를 다시
  # undecided 로 냈으면 RESOLVED_GAP_REPEATED: 이 턴은 수용하지 않고(role_session_accept·저널 갱신 없음) 근거(해결 ID·답·반환 항목·반복 턴 전/후 tree)를
  # unit-dir/resolved-gap-repeated.json 에 남겨 멈춘다. 새 체크포인트를 쓰지 않고(사용자 답은 유효한 채로 남는다) 자동 재시도·세션 초기화·자동 원복도 없다.
  # 재실행은 사용자가 작업 트리를 expected(반복 턴 이전)로 되돌린 뒤에만 같은 세션으로 돈다(위 사전 가드). 표현만 비슷한 새 질문·같은 질문의 다른 위치는
  # 완전 일치가 아니므로 정상 UNDECIDED 로 간다(별도 모델 검증 없음). 이미 확정된 세션에 반복 턴의 문맥이 남는 것은 되돌릴 수 없어 재개 프롬프트의
  # 서열(합의 문서 → 현재 코드 → 세션 기억)이 덮는다 — 완전한 격리는 명시적 handoff(세션 교체)가 필요하며 여기서는 하지 않는다.
  if [ "$status" = UNDECIDED ] && [ -n "$resolved_gaps" ]; then
    local repeated
    repeated="$(resolved_gap_repeated_items "$resolved_gaps" "$result")" || env_error "RESOLVED_GAP_REPEATED 판정(jq) 실패"
    if [ "$(printf '%s' "$repeated" | jq 'length')" -gt 0 ]; then
      jq -n --arg unit "$unit_id" --arg label "$tag-$stamp" --arg result "$result" --argjson rep "$repeated" \
        --arg expected "$before_tree" --arg observed "$after_tree" --arg now "$(date '+%FT%T%z')" \
        '{active:true, unit_id:$unit, label:$label, result:$result, repeated:$rep, expected:$expected, observed:$observed, session_accepted:false, recorded_at:$now}' \
        > "$unit_dir/resolved-gap-repeated.json.tmp" && mv "$unit_dir/resolved-gap-repeated.json.tmp" "$unit_dir/resolved-gap-repeated.json" \
        || env_error "resolved-gap-repeated.json 기록 실패"
      log "[RESOLVED_GAP_REPEATED] unit $unit_id: 이미 결정된 미결정을 같은 질문·같은 위치로 재반환(세션 미수용) — $(printf '%s' "$repeated" | jq -r '[.[] | "[\(.key)] (\(.location)) \(.question) → \(.answer)"] | join(" ; ")')"
      stop_need_user RESOLVED_GAP_REPEATED "unit $unit_id 워커가 사용자가 이미 결정한 미결정($(printf '%s' "$repeated" | jq -r '[.[].key] | join(",")'))을 같은 질문·같은 위치로 다시 반환했다 — 이 턴은 수용하지 않았고 자동 재시도·세션 초기화·자동 원복 없음. 그 턴의 코드 변경(git diff $before_tree $after_tree)을 확인한 뒤 작업 트리를 $before_tree 로 되돌리고, 결정이 이 unit closure 의 DEC(resolved_gap_refs 에 그 gap key)에 실제로 반영됐는지 확인해 재실행(같은 세션 워커 턴 재개; 근거: $unit_dir/resolved-gap-repeated.json, 결과 $result). 계약을 더 고쳐야 하면 기존 post-DOC_GAP 계약대로 doc-gap-resume.json 을 치우고 재실행(impl 재합의)"
    fi
  fi
  # ---------- 결과 수용: 모든 게이트(index·manifest·기준선·write-set)와 결과 계약 검사·반복 미결정 판정을 지난 뒤에만 ----------
  # 세션 확정은 어댑터 공용 role_session_accept 가 한다 — claude 는 .new 세션 ID 커밋, codex 는 원장 .new 확정 + resume marker 해제.
  # 워커는 세션 재사용이 계약이므로 수용 실패(codex thread.started 미확정 등)는 조용히 fresh 로 돌지 않고 명시적으로 멈춘다.
  # UNDECIDED 결과도 유효한 턴이다(사용자 결정 뒤 같은 세션이 이어 받는다) — 수용은 status 와 무관하게 여기서 한다.
  role_session_accept WORKER "$FEATURE_WORKER_SESSION" "$tag-$stamp${unit_id:+ (unit $unit_id)}" \
    || env_error "워커 세션 수용(role_session_accept) 실패 — 이번 호출의 세션을 확정하지 못했다(codex 면 thread.started.thread_id 미확정). 자동 fresh 전환 없음"
  # 수용 뒤 저널 갱신: claude 는 세션 ID 동기화(+결속), codex 는 결속 여부만 — thread_id 는 원장에만 둔다
  worker_session_sync_id || env_error "worker-session.json 세션 ID 동기화 실패"
  worker_session_mark_bound || env_error "worker-session.json 세션 결속(session_bound) 기록 실패"
  log "워커${unit_id:+ (unit $unit_id)} status: $status / undecided: $n / delegated_choices: $(jq '.delegated_choices|length' "$result")"
  # native 재실행 pass 의 정상 수용(DONE): 이 프로세스가 결과를 직접 받았으므로 같은 작업 단위의 다음 호출이 이어 받을 사슬을 세운다(압축 관측 플래그는 위 판정 그대로).
  # UNDECIDED·게이트 중단·수용 실패는 곧 실행이 끝나므로 세우지 않는다 — 다음 실행은 full 이다.
  if [ "$native_resume" -eq 1 ] && [ "$status" = DONE ]; then
    _WORKER_RULES_EPOCH="${unit_id:-$tag}"; _WORKER_RULES_GEN="$(worker_journal_generation)"
    # unit 밖 호출은 문맥 블록 전문을 실었던 요청(복원한 delivery 의 context.mode full)일 때만 snapshot 을 세운다(옛 요청 — delivery 없음 — 은 그대로)
    if [ -n "$unit_dir" ] || [ "$(printf '%s' "$delivery" | jq -r '.context.mode // ""' 2>/dev/null)" = full ]; then
      _WORKER_CONTEXT_SNAPSHOT="$(cat "$IMPL_CONTEXT_FILE")" || env_error "implementation-context.json 읽기 실패"
    fi
    # 참조 확인 집합: 요청 발행 때 기록한 호출 뒤 확인 집합(delivery.reference.known_after). 없으면(옛 요청) 모름
    _WORKER_REFERENCE_KNOWN="$(printf '%s' "$delivery" | jq -ce '.reference.known_after | arrays' 2>/dev/null)" || unset _WORKER_REFERENCE_KNOWN
  fi
  jq -r '.undecided[]? | "  [UNDECIDED] \(.location) [paths: \(.paths | join(", "))]: \(.decision_needed)"' "$result"
  if [ "$status" = UNDECIDED ]; then
    # DOC_GAP 이든 USER_DECISION 이든 구현 시점에 워커가 정할 권한이 없는 solution-shape 선택이다 — 둘 다 사용자 판단으로 간다(kind 는 진단 정보).
    # impl 재합의(검증자·디자이너)로 돌아가지 않는다: 체크포인트(doc-gap-resume.json, 이 호출 후 tree 포함)를 남기고 NEED_USER. 사용자가 답하면
    # 같은 워커(unit 이면 그 unit 부터, review-gap 이면 같은 리뷰로)가 바로 다시 돈다. 이 unit 은 완료 처리하지 않는다.
    doc_gap_record_worker "$result" "$unit_id" "${DOC_GAP_REVIEW:-}" "$after_tree" || env_error "doc-gap-resume.json 기록 실패"
    # 이 턴이 빠른 검사 수정 턴(check-fix)이면 그 진행 기록을 사용자에게 돌아가기 전에 닫는다(러너가 정의한 함수 — 하네스 단독 실행에는 없다).
    # 닫지 않으면 사용자는 미결정을 받았는데 내부 상태는 '수정 턴 진행 중'으로 남는다. 이 지점은 게이트·결과 계약·세션 수용·체크포인트 기록이 모두 끝난 뒤다.
    ! declare -F check_fix_pending_close_undecided >/dev/null || check_fix_pending_close_undecided "$tag" "$result" "$after_tree"
    log "워커 미결정 항목 — 사용자 결정 필요:"; doc_gap_report
    local gap_guide; gap_guide="$(doc_gap_scope_extension_hint)"; [ -n "$gap_guide" ] || gap_guide=" $(decision_record_guide DOC_GAP)"
    stop_need_user UNDECIDED "워커${unit_id:+ (unit $unit_id)} 의 undecided 항목을 사용자에게 질문 → 답을 --record-decision 으로 원장(decisions.jsonl)에 기록하고(명령과 입력은 이 안내 끝에 있다) → 그 결정을 담은 approach DEC 를 추가·수정해 resolved_gap_refs 에 그 key 를 넣은 초안(--contract-draft)을 수용 → 재실행(검증자·디자이너 없이 ${unit_id:+unit $unit_id 부터 }워커 재개). 단, 답이 구현 수단이 아니라 요구·외부 동작·설계 자체를 바꾸면 gap 답이 아니라 새 제품 요구다 — scope=design 결정과 request amendment·design 절 변경으로 기록한다(정상 design → impl 재합의, 이 gap 우회 경로 아님). 항목: $(doc_gap_field '[.gaps[] | "[\(.key)] \(.question) (options: \(.options|join(" | ")); tag: \(.tag))"] | join(" ; ")').$gap_guide"
  fi
}

