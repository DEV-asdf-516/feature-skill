#!/usr/bin/env bash
# 리뷰어 진입에 필요한 검사 근거를 확인한다.

# ---------- 프로젝트 빠른 검사 게이트 (선택 — FAST_CHECK_CMD 미설정이면 생략 로그만) ----------
# 리뷰어 호출(또는 저장된 리뷰 출력·승인 재사용) 직전에 한 번 부른다. 통과·미설정이면 돌아오고, 규칙 위반은 exit 5, 실행 오류는 exit 6 으로 끝낸다.
# 리뷰 체크포인트는 건드리지 않는다 — 이 중단은 리뷰 결과가 아니므로 리뷰 JSON 을 만들지 않고, 수정자(리뷰 JSON 이 입력 계약이다)도 부르지 않는다.
# 재실행은 같은 체크포인트로 돌아와 검사부터 다시 한다(코드가 바뀌었으면 기존 재개 규칙이 새 attempt Round 1 로 보낸다).
# 실행 오류를 위반으로 보내지 않는다: 도구가 못 돈 것을 코드 수정으로 풀 수 없고, 검사가 코드를 바꿨으면 그 진단은 지금의 코드에 대한 것이 아니다.
fast_check_gated=0; review_fast_receipt=""
fast_check_gate() { # label
  local fc_rc=0 gate_key=""
  fast_check_gated=1; review_fast_receipt=""
  if fast_check_configured && [ "$(role_backend REVIEWER)" = claude_native ]; then
    gate_key="$(fast_check_inputs 2>/dev/null)" || gate_key=""
  fi
  fast_check_run "$1" || fc_rc=$?
  if [ "$fc_rc" = 0 ] && [ -n "$gate_key" ]; then
    review_fast_receipt="$(fast_check_receipt "$gate_key" 2>/dev/null)" || review_fast_receipt=""
  fi
  case "$fc_rc" in
    0|10) return 0;;
    20)
      echo "[STOP] FAST_CHECK_VIOLATION: 프로젝트 빠른 검사가 규칙 위반을 보고함($1) — 리뷰어를 부르지 않았다. 진단 원본: $FAST_CHECK_LOG, 기록: $FAST_CHECK_RECORD" >&2
      jq -n --arg label "$1" --arg log "$FAST_CHECK_LOG" --arg record "$FAST_CHECK_RECORD" --arg rc "$FAST_CHECK_EXIT_CODE" \
        '{phase:"impl", status:"FAST_CHECK_VIOLATION", label:$label, log:$log, record:$record, exit_code:($rc|tonumber)}' > "$WORK_DIR/state.json"
      exit 5;;
    30)
      echo "[STOP] FAST_CHECK_ERROR($FAST_CHECK_KIND): 프로젝트 빠른 검사를 끝까지 실행하지 못했다($1) — $FAST_CHECK_DETAIL. 성공·생략·규칙 위반 어느 것으로도 처리하지 않았고 리뷰어·수정자를 부르지 않았다. 로그: $FAST_CHECK_LOG, 기록: $FAST_CHECK_RECORD" >&2
      jq -n --arg label "$1" --arg log "$FAST_CHECK_LOG" --arg record "$FAST_CHECK_RECORD" --arg rc "$FAST_CHECK_EXIT_CODE" --arg kind "$FAST_CHECK_KIND" --arg detail "$FAST_CHECK_DETAIL" \
        '{phase:"impl", status:"FAST_CHECK_ERROR", kind:$kind, detail:$detail, label:$label, log:$log, record:$record, exit_code:($rc|tonumber)}' > "$WORK_DIR/state.json"
      exit 6;;
    *) echo "[FAIL] 프로젝트 빠른 검사 헬퍼 실패(스냅샷·기록 불가, rc $fc_rc) — 검사 결과를 알 수 없으므로 진행하지 않는다" >&2; exit 1;;
  esac
}

# ---------- 수정자 뒤 Unit 정적 검사 증거 확인 (선택 — UNIT_CHECK_CMD 미설정·구현 단위 없음이면 아무것도 하지 않는다) ----------
# 수정자가 이미 검사한 unit 의 코드를 고쳤으면, 다음 리뷰어(유료)를 부르기 전에 러너에게 돌려보내 그 unit 의 검사만 다시 돌리게 한다(exit 7).
# 여기서는 판정만 한다(지문 비교 — 검사 명령·모델 0회). 재검증·위반 처리(UNIT_CHECK_STALE_VIOLATION)는 러너의 기존 경로(unit_checks_refresh) 하나뿐이다 —
# 새 루프·새 한도가 아니다. 체크포인트(다음 라운드 REVIEWER_PENDING)를 남긴 뒤에 부르므로 돌아온 실행은 수정자를 다시 부르지 않는다.
# 이 판정이 없어도 러너가 verify 진입에서 같은 재검증을 하므로 안전성은 같다 — 차이는 위반 코드에 리뷰어 호출 1회를 쓰느냐뿐이다.
unit_check_evidence_gate() { # label
  declare -F unit_check_evidence_current >/dev/null || return 0
  { [ -f "$UNITS_MANIFEST_LOCK" ] && unit_check_configured; } || return 0
  local u tree
  tree="$(snapshot_worktree_tree)" || { echo "[FAIL] 작업 트리 스냅샷 실패(Unit 정적 검사 증거 확인, $1)" >&2; exit 1; }
  for u in $(unit_ids); do
    unit_check_evidence_current "$u" "$tree" && continue
    echo "[STOP] UNIT_CHECK_EVIDENCE_STALE: unit $u 의 Unit 정적 검사 증거가 지금의 코드에 대한 것이 아니다($UNIT_CHECK_EVIDENCE_WHY, $1) — 리뷰어를 부르지 않고 러너로 돌아가 검사부터 다시 한다" >&2
    jq -n --arg label "$1" --arg unit "$u" --arg why "$UNIT_CHECK_EVIDENCE_WHY" \
      '{phase:"impl", status:"UNIT_CHECK_EVIDENCE_STALE", label:$label, unit:$unit, why:$why}' > "$WORK_DIR/state.json"
    exit 7
  done
}
