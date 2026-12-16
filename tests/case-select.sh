#!/usr/bin/env bash
# =============================================================
# tests/case-select.sh — 스모크 사례 선택·완료 기록. 사례를 나눠 돌리는 스모크가 source 한다(tests/run-smokes.sh 의 분할 실행과 짝).
# 분할 선언: 스모크 파일의 머리 주석에 "# smoke-shards: C1 | C2 C3 | C4" 한 줄. '|' 로 나뉜 묶음 하나가 실행기의 작업 하나다.
#   한 묶음 안의 사례는 같은 프로세스에서 순서대로 돈다(앞 사례의 상태를 읽는 사례는 같은 묶음에 둔다).
# 환경(실행기가 준다):
#   SMOKE_CASES     공백으로 나눈 사례 ID. 비었거나 없으면 전부 돈다(직접 실행·종전 호출과 같다).
#   SMOKE_CASE_LOG  끝낸 사례 ID 를 한 줄씩 적을 파일. 실행기는 이 기록이 그 묶음의 사례와 정확히 같을 때만(누락·중복·남의 사례 없이) 통과로 센다.
# 사용:
#   if smoke_case C2; then … smoke_case_done C2; fi
# =============================================================
smoke_case() { # id → 0 이면 이 실행에서 그 사례를 돈다
  [ -n "${SMOKE_CASES:-}" ] || return 0
  case " $SMOKE_CASES " in *" $1 "*) return 0;; esac
  return 1
}
smoke_case_done() { # id — 사례 하나를 끝냈다
  [ -z "${SMOKE_CASE_LOG:-}" ] || printf '%s\n' "$1" >> "$SMOKE_CASE_LOG"
}
