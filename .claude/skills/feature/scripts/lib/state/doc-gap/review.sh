#!/usr/bin/env bash
# 리뷰 gap을 처리한 워커의 재사용 근거를 관리한다.

# ---------- review-gap 워커 실행 식별자·실행 기록 (doc-gap-resume.json 의 worker_run) ----------
# review-gap 워커 결과를 다시 쓰려면 "그 결과가 바로 이 gap 의 것"임이 증명돼야 한다. tree 비교만으로는 부족하다 — 앞 gap 의 워커가 코드를 바꾸지 않고
# DONE 으로 끝났으면 before/after tree 가 다음 gap 의 source tree 와 모두 같아, 다음 gap 의 워커를 부르지 않고 리뷰로 넘어간다(feature 061).
# 식별자 = 리뷰 경로 + 리뷰 **내용** + origin·attempt·round + 미결정 ID(key·tag·질문·선택지·위치) + 앞선 해결 기록 + 사용자 결정(답 레코드 canonical JSON)
#          + 관련 계약(수리 시점에 고정한 impl 입력 지문 — implementation/approach/범위/units/scope=impl 결정/conventions)의 해시.
#   시각·tree 는 넣지 않는다(재실행해도 같은 값). 새 gap 이 기록되면 체크포인트가 새로 쓰여 worker_run 이 없으므로 앞 gap 의 결과는 구조적으로 재사용될 수 없다.
# worker_run = {identity, state:STARTED|DONE, before_tree, result, prior_result_sha256, after_tree, result_sha256} — 체크포인트와 같은 tmp+mv 로 쓴다.
#   STARTED: 호출 직전(그 시점에 남아 있던 결과 파일의 해시 = prior_result_sha256 — 앞 gap 의 결과와 이번 호출의 결과를 구별한다)
#   DONE   : run_worker 가 모든 게이트·세션 수용을 지나 유효한 DONE 으로 돌아온 뒤(결과 파일 해시·after tree 를 식별자와 함께 고정)
doc_gap_worker_identity() {
  local review tag
  review="$(doc_gap_field '.review // ""')"
  {
    printf 'review-gap-worker-v1\0%s\0' "$review"
    if [ -n "$review" ] && [ -f "$review" ]; then sha256_stdin < "$review"; else printf 'ABSENT'; fi; printf '\0'
    jq -Sc '{origin, attempt, round, unit_id, gaps:[.gaps[] | {key, tag, question, options, location}],
             prior:[(.prior_gaps // [])[] | {tag, review:(.review // ""), answer:(.answer // "")}], resolved_impl_fingerprint}' "$DOC_GAP_RESUME" || return 1
    printf '\0'
    while IFS= read -r tag; do printf '%s\0%s\0' "$tag" "$(doc_gap_answer_line "$tag")"; done < <(doc_gap_field '.gaps[].tag')
  } | sha256_stdin
}
doc_gap_worker_run_start() { # identity before_tree result_path
  local prior_sha=""
  if [ -f "$3" ]; then prior_sha="$(sha256_stdin < "$3")" || return 1; fi
  jq --arg id "$1" --arg b "$2" --arg r "$3" --arg p "$prior_sha" --arg now "$(date '+%FT%T%z')" \
    '.worker_run={identity:$id, state:"STARTED", before_tree:$b, result:$r, prior_result_sha256:$p, started_at:$now} | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
doc_gap_worker_run_done() { # after_tree
  local result sha
  result="$(doc_gap_field '.worker_run.result // ""')"
  worker_result_valid "$result" && worker_handoff_context_valid "$result" "" && jq -e '.status=="DONE"' "$result" >/dev/null 2>&1 || return 1
  sha="$(sha256_stdin < "$result")" || return 1
  jq --arg a "$1" --arg s "$sha" --arg now "$(date '+%FT%T%z')" \
    '.worker_run += {state:"DONE", after_tree:$a, result_sha256:$s, finished_at:$now} | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
# WORKER_PENDING 에서 review-gap 워커를 부를지 판정한다(모델 호출 없음). stdout 은 사유/기대 tree, 반환값이 판정이다:
#   0  호출   — 이 gap 의 실행 기록이 없고 현재 tree == 체크포인트 source tree, 또는 시작만 기록됐고(STARTED) tree 가 호출 전 그대로이며
#               결과 파일이 없거나(run_worker 가 호출 직전에 지운다) 비었거나 시작 기록 당시 내용 그대로다(= CLI 가 결과를 쓰지 않았다)
#               (기존 정책: 결과 없이 tree 도 그대로면 재실행해도 같은 편집이 중복될 위험이 없다)
#   10 재사용 — 같은 식별자 + DONE 기록 + 호출 전 tree == 체크포인트 source tree + 현재 tree == 기록된 after tree + 결과 파일이 기록 당시 내용 그대로인 유효한 DONE.
#               코드 변경이 없던 실행(before == after)도 같은 조건으로 재사용된다
#   11 source tree 불일치 — stdout 은 기대 tree. 조용히 진행하지 않는다(DOC_GAP_SOURCE_CHANGED)
#   12 불확실 — 식별자가 다르거나, 시작만 기록됐는데 결과 파일이 시작 기록 당시와 다른 내용으로 남아 있거나(유효한 JSON 인지와 무관 — CLI 가 실제로 돌아 무언가를 썼다,
#               게이트·세션 수용 완료 여부 불명), 결과 파일이 완료 기록과 다르다. 자동 재호출하지 않는다
doc_gap_worker_run_verdict() { # identity cur_tree
  local identity="$1" cur_tree="$2" state before after result cur_sha=""
  if ! jq -e '.worker_run | type=="object"' "$DOC_GAP_RESUME" >/dev/null 2>&1; then
    [ "$cur_tree" = "$(doc_gap_field '.source_tree')" ] && return 0
    doc_gap_field '.source_tree'; return 11
  fi
  state="$(doc_gap_field '.worker_run.state // ""')"; before="$(doc_gap_field '.worker_run.before_tree // ""')"
  after="$(doc_gap_field '.worker_run.after_tree // ""')"; result="$(doc_gap_field '.worker_run.result // ""')"
  if [ "$(doc_gap_field '.worker_run.identity // ""')" != "$identity" ]; then
    printf '기록된 review-gap 워커 실행(%s)의 식별자가 지금의 리뷰 내용·미결정·사용자 결정·계약과 다르다' "$state"; return 12
  fi
  if [ -n "$result" ] && [ -f "$result" ]; then cur_sha="$(sha256_stdin < "$result")" || { printf '결과 파일 해시 계산 실패'; return 12; }; fi
  case "$state" in
    DONE)
      [ "$before" = "$(doc_gap_field '.source_tree')" ] || { printf '기록된 호출 전 tree(%s)가 체크포인트 source tree 와 다르다' "$before"; return 12; }
      [ "$cur_tree" = "$after" ] || { printf '%s' "$after"; return 11; }
      worker_result_valid "$result" && worker_handoff_context_valid "$result" "" && jq -e '.status=="DONE"' "$result" >/dev/null 2>&1 && [ "$cur_sha" = "$(doc_gap_field '.worker_run.result_sha256 // ""')" ] \
        || { printf '결과 파일(%s)이 완료 기록 당시와 다르거나 유효한 DONE 이 아니다' "$result"; return 12; }
      return 10;;
    STARTED)
      [ "$cur_tree" = "$before" ] || { printf '%s' "$before"; return 11; }
      # 결과 파일이 시작 기록 당시와 다른 내용으로 남아 있으면 CLI 가 실제로 돌았다 — 그 내용이 유효한 결과인지와 무관하게 자동 재호출하지 않는다
      # (깨진 결과를 남긴 호출도 세션에는 턴이 들어갔을 수 있다 — 같은 프롬프트의 중복 전송 금지). 빈 파일은 결과가 아니다(run_worker 의 WORKER_RESULT_MISSING 과 같은 기준).
      if [ -n "$cur_sha" ] && [ -s "$result" ] && [ "$cur_sha" != "$(doc_gap_field '.worker_run.prior_result_sha256 // ""')" ]; then
        if worker_result_valid "$result"; then
          printf '호출은 시작됐고 이번 호출의 유효한 결과(%s, status %s)가 남아 있지만 완료 기록(게이트·세션 수용 통과)이 없다' "$result" "$(jq -r '.status' "$result")"
        else
          printf '호출은 시작됐고 결과 파일(%s)이 시작 기록 당시와 다른 내용으로 남아 있지만 유효한 결과가 아니고 완료 기록도 없다 — CLI 가 실제로 수행됐을 수 있다(원본 로그·세션 기록으로 호출이 수행되지 않았음을 확인했다면 그 결과 파일을 치우고 재실행하면 워커부터 다시 돈다)' "$result"
        fi
        return 12
      fi
      return 0;;
    *) printf '알 수 없는 worker_run.state: %s' "$state"; return 12;;
  esac
}
# REVIEW_PENDING 에서 리뷰로 들어가도 되는지 판정한다(모델 호출 없음) — WORKER_PENDING 의 재사용 판정(10)과 같은 증명을 단계가 넘어간 뒤에도 요구한다.
#   REVIEW_PENDING 은 "review-gap 워커가 끝났다"는 주장일 뿐이다: 완료 기록 뒤에 결과 파일·리뷰·결정이 바뀌었거나 체크포인트에 실행 기록이 없으면 그 주장을 믿지 않는다.
#   0  진입 — worker_run 이 DONE 이고 체크포인트 source tree == 기록된 after tree 이고 식별자가 지금과 같고 결과 파일이 완료 기록 당시 내용의 유효한 DONE 이며, (리뷰가 아직 진행되지 않았으면) 현재 tree == 기록된 after tree
#   11 source tree 불일치(stdout = 기대 tree)   12 불확실(stdout = 사유)
# tree 는 리뷰 루프가 이 워커 뒤로 아직 아무것도 진행하지 않았을 때만 본다: 리뷰어가 REQUEST_CHANGES 를 내면 수정자가 tree 를 바꾸는 것이 정상이고,
#   그 뒤의 tree 귀속은 리뷰 루프의 체크포인트(review-impl.json 의 작업 트리 지문)가 판정한다. '진행됨' = review-impl.json 이 초기화 상태(NONE)가 아니거나,
#   러너가 리뷰 루프의 사용자 반환(DEADLOCK/MAX_ROUNDS/REVIEW_OUTPUT_INVALID — 체크포인트가 초기화될 수 있다)을 worker_run.review_progressed 로 남겼다.
doc_gap_review_progressed() {
  jq -e '.worker_run.review_progressed == true' "$DOC_GAP_RESUME" >/dev/null 2>&1 && return 0
  [ -f "$WORK_DIR/review-impl.json" ] && jq -e '(.next_step // "NONE") != "NONE"' "$WORK_DIR/review-impl.json" >/dev/null 2>&1
}
doc_gap_mark_review_progressed() {
  jq -e '.worker_run | type=="object"' "$DOC_GAP_RESUME" >/dev/null 2>&1 || return 0
  jq --arg now "$(date '+%FT%T%z')" '.worker_run.review_progressed=true | .updated_at=$now' "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
doc_gap_review_entry_verdict() { # identity cur_tree
  local identity="$1" cur_tree="$2" state after result cur_sha=""
  if ! jq -e '.worker_run | type=="object"' "$DOC_GAP_RESUME" >/dev/null 2>&1; then
    printf 'REVIEW_PENDING 체크포인트에 review-gap 워커 실행 기록(worker_run)이 없다 — 워커 완료를 증명할 수 없다'; return 12
  fi
  state="$(doc_gap_field '.worker_run.state // ""')"; after="$(doc_gap_field '.worker_run.after_tree // ""')"; result="$(doc_gap_field '.worker_run.result // ""')"
  [ "$state" = DONE ] || { printf 'REVIEW_PENDING 인데 review-gap 워커 실행 기록이 완료(DONE)가 아니다(%s)' "${state:-없음}"; return 12; }
  # WORKER_PENDING 의 '호출 전 tree == source tree' 에 대응하는 검사: REVIEW_PENDING 으로 넘어갈 때 source_tree 는 워커의 after tree 로 갱신된다
  # (doc_gap_set_step REVIEW_PENDING <after>). 둘이 다르면 체크포인트와 실행 기록이 같은 실행을 가리키지 않는다.
  [ -n "$after" ] && [ "$after" = "$(doc_gap_field '.source_tree')" ] \
    || { printf '완료 기록의 after tree(%s)가 REVIEW_PENDING 체크포인트의 source tree 와 다르다' "${after:-없음}"; return 12; }
  if [ "$(doc_gap_field '.worker_run.identity // ""')" != "$identity" ]; then
    printf '완료 기록된 review-gap 워커 실행의 식별자가 지금의 리뷰 내용·미결정·사용자 결정·계약과 다르다'; return 12
  fi
  if [ -n "$result" ] && [ -f "$result" ]; then cur_sha="$(sha256_stdin < "$result")" || { printf '결과 파일 해시 계산 실패'; return 12; }; fi
  worker_result_valid "$result" && worker_handoff_context_valid "$result" "" && jq -e '.status=="DONE"' "$result" >/dev/null 2>&1 && [ "$cur_sha" = "$(doc_gap_field '.worker_run.result_sha256 // ""')" ] \
    || { printf '결과 파일(%s)이 완료 기록 당시와 다르거나 유효한 DONE 이 아니다' "$result"; return 12; }
  if ! doc_gap_review_progressed; then
    [ "$cur_tree" = "$after" ] || { printf '%s' "$after"; return 11; }
  fi
  return 0
}
