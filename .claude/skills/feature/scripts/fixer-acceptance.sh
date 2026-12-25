#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/fixer-acceptance.sh
# 수정자 결과의 수용 판정 — disposition 파일 검증과 원장 반영, codex resume 불수용 표식
# impl-review-loop.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
# 전제 전역: ATTEMPT_DIR·attempt·DECISIONS_JOURNAL·WORK_DIR(impl-review-loop.sh 와 런타임 로더가 정한다).
# =============================================================

# 위반 사유(없으면 빈 출력): disposition 파일 검증(contract_dispositions_records — 디자이너와 같은 검사). out-records 에 원장 레코드를 쓴다.
fixer_dispositions_violation() { # dispositions-file review-file round out-records
  local tmp ids rc=0 diags
  tmp="$ATTEMPT_DIR/.fixer-dispositions-check"; mkdir -p "$tmp" || return 1
  : > "$tmp/diags"
  ids="$(jq -c '[.issues[].id]' "$2")" || return 1
  [ -f "$1" ] || { printf '%s 이 없어졌다' "$1"; return 0; }
  contract_dispositions_records FIXER review "$3" "$ids" "$1" "$4" "$tmp/diags" "$tmp" "$attempt" || rc=$?
  [ "$rc" -eq 0 ] || return 1
  diags="$(jq -c '.' "$tmp/diags" | awk 'NR <= 20' | paste -sd' ' -)"
  [ -z "$diags" ] || printf '수정자 disposition 파일(%s)이 계약에 맞지 않는다: %s' "$1" "$diags"
}
# 수정자 disposition 의 원장 반영(설계 4.7): 그 라운드 파일을 검증해 원장에 정확히 한 번 붙인다. 앞선 실행이 이 라운드의 검증된 레코드(.accepted.jsonl)를 이미 원장에 붙인 뒤 중단됐으면 다시 붙이지 않는다.
# 검증에 실패한 파일의 판정은 원장에도 리뷰 입력에도 들어가지 않는다. 실패는 1.
fixer_dispositions_commit() { # round review-file
  local tag file records why
  tag=$(printf '%02d' "$1"); file="$ATTEMPT_DIR/fixer-dispositions-round-$tag.jsonl"; records="${file%.jsonl}.accepted.jsonl"
  if [ -s "$records" ] && [ -f "$DECISIONS_JOURNAL" ] && [ -z "$(grep -vxFf "$DECISIONS_JOURNAL" "$records")" ]; then return 0; fi
  why="$(fixer_dispositions_violation "$file" "$2" "$1" "$records.tmp")" || { echo "[FAIL] 수정자 disposition 파일 검사 실패" >&2; return 1; }
  [ -z "$why" ] || { echo "[FAIL] $why — 원장에 붙이지 않았다(체크포인트 FIXER_PENDING 그대로). 파일을 확인한 뒤 재실행" >&2; return 1; }
  { mv "$records.tmp" "$records" && contract_journal_append "$records"; } || { echo "[FAIL] 수정자 판정을 원장에 붙이지 못함($DECISIONS_JOURNAL)" >&2; return 1; }
}

# 수정자 세션 불수용 중단: codex resume 의 이벤트 thread id 가 원장과 달라 어댑터(run_edit_role)가 결과를 받지 않았다.
# 일반 CLI 비정상 종료(rc≠0 + 범위 안 변경 → 리뷰어가 partial fix 로 판정)와 다르다 — 변경이 어느 스레드의 것인지 모르므로
# 세션 수용(role_session_accept 는 marker 를 무조건 지운다)·다음 리뷰로 가지 않는다. 변경·marker·체크포인트(FIXER_PENDING)를 그대로 두고 exit 1
# (자동 원복·자동 재호출·stop_with 초기화 없음). 사유는 marker 자체에 남긴다(unaccepted) — 뒤쪽 CLI 판정과 다음 실행의 재개 판정이 같은 사실을 봐야 한다.
# config.sh 는 설치가 덮어쓰지 않는 파일이므로 이 판정은 config.sh 헬퍼가 아니라 이 스크립트에 둔다(런타임 계약 표식 불변).
fixer_marker_mark_unaccepted() { # marker reason
  jq --arg r "$2" --arg now "$(date '+%FT%T%z')" '.unaccepted=$r | .unaccepted_at=$now' "$1" > "$1.tmp" && mv "$1.tmp" "$1"
}
fixer_marker_stop_if_unaccepted() { # marker where
  local why key
  [ -f "$1" ] || return 0
  why="$(jq -r '.unaccepted // ""' "$1" 2>/dev/null)"
  [ -n "$why" ] || return 0
  key="$(jq -r '.key // ""' "$1" 2>/dev/null)"
  echo "[STOP] $why: 수정자 codex resume(${key:-?}, $2)의 결과가 불수용됨 — 이벤트 thread id 가 세션 원장과 다르다. 작업 트리 변경은 원복하지 않고 보존하며, 세션 수용·리뷰어 호출 없이 중단한다(일반 CLI_EXIT_STATUS_MISMATCH 복구 대상이 아님). 이벤트 로그($WORK_DIR/reviews/impl-attempt-*/fixer-round-*.raw.events.jsonl)와 변경을 확인한 뒤 $1 를 치우고 재실행 — 그 전의 재실행은 모델 호출 0회로 같은 사유로 멈춘다." >&2
  exit 1
}
fixer_session_stop_if_unaccepted() { # session_key where
  fixer_marker_stop_if_unaccepted "$(codex_resume_marker "$1")" "$2"
}
# 재실행 진입 판정: 불수용 표시가 남은 수정자 marker 가 하나라도 있으면 체크포인트 상태와 무관하게 멈춘다.
# 체크포인트(FIXER_PENDING)에 기대지 않는다 — 같은 수정자 호출이 범위 위반 등 다른 게이트에도 걸리면 stop_with 가 체크포인트를 NONE 으로 초기화하고,
# 그 오류만 복구한 재실행은 새 attempt·리뷰어로 넘어가 확인되지 않은 스레드의 변경을 승인할 수 있다. marker 가 유일한 사실 원천이다.
fixer_stop_if_any_unaccepted() {
  local m
  for m in "$WORK_DIR"/.session-fixer-a*.resume-pending.json; do   # codex_resume_marker 의 경로 규칙(.session-<key>.resume-pending.json), key = fixer-a<attempt>
    fixer_marker_stop_if_unaccepted "$m" "재실행"   # glob 불일치(파일 없음)는 -f 검사에서 걸러진다
  done
}
