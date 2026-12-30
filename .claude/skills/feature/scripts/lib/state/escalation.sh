#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/state/escalation.sh
# 합의 단계 사용자 에스컬레이션 수리 체크포인트 + consensus_stage_accepted.
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# (분리 전 config.sh 기준 1908–2051)
# =============================================================

# =============================================================
# 합의 단계 사용자 에스컬레이션 수리 체크포인트 — $WORK_DIR/user-escalation-resume-<target>.json  (target = design | impl)
#   합의 루프가 ASK_USER / DEADLOCK / MAX_ROUNDS_EXCEEDED 로 멈추면 그 단계의 미해결 blocker 는 사용자에게 간다. 사용자의 명시적 결정이 그 blocker 의
#   최종 결정이며, 모든 blocker 가 결정되면 같은 단계의 검증자·디자이너를 다시 부르지 않고 다음 단계(design → impl, impl → worker)로 간다.
#   USER_RESOLVED 는 검증자 PASS 가 아니다 — consensus-<target>.json 을 PASS 로 만들지 않고 리뷰 JSON 의 BLOCK 도 그대로 둔다. 대신 이 파일이
#   "실제 마지막 리뷰(경로 + 내용 해시 + blocker 사본) + 발생 시점 입력 지문 + 사용자가 답한 줄 + 수리 시점 입력 지문" 을 별도 provenance 로 든다.
#   next_step: WAITING_USER(답 전 — 모델 호출 0회) → USER_RESOLVED(모든 blocker 에 답, 수리 지문 고정) / SUPERSEDED(전제가 깨져 정상 재합의로 넘어감 — 근거 보존용)
#   답(blocker 마다 하나, 발생 뒤에 원장 decisions.jsonl 에 **추가된** USER_DECISION 만 인정):
#     {"type":"USER_DECISION","id":"UD-…","scope":"<target>","question":"<질문·쟁점 포함>","answer":"<답>","link":{"kind":"ESCALATION","key":"<blocker id>"},…}
#     scope 는 발생 단계와 같아야 하고 답은 placeholder 가 아니어야 한다. ASK_USER 의 선택이든 REVISE_DOC 요구의 수용/기각이든 같은 형식이다.
#     link.kind=ESCALATION 은 구현 후 gap 의 WORKER_GAP / REVIEW_ISSUE 링크와 다르고 서로의 답으로 인정되지 않는다.
#   우회가 성립하는 범위(그 밖은 전부 종전 규칙 — 정상 재합의):
#     - 대기 중 바뀌어도 되는 것: 그 단계 절(design: design / impl: implementation·approach)과 원장의 **추가**.
#     - 대기 중 바뀌면 안 되는 것(frozen, fingerprint-input escalation-frozen-*): request 절·SRC 파일, conventions.md, (impl) design·units 절·파생 feature scope·scope=design 결정,
#       원장의 기존 줄, 검증 계약·체크포인트 버전, 리뷰 JSON 내용. 하나라도 달라지면 에스컬레이션은 SUPERSEDED 가 되고 Round 1 부터 재합의한다.
#     - 수리 뒤: 수리 시점의 PASS 지문(consensus_pass_fingerprint) 과 현재가 같을 때만 재사용한다. 문서·결정·범위·conventions 를 또 바꾸면 무효다.
# =============================================================
USER_ESCALATION_VERSION=2
user_escalation_file() { printf '%s/user-escalation-resume-%s.json' "$WORK_DIR" "$1"; }
user_escalation_field() { jq -r "$2" "$(user_escalation_file "$1")"; } # target jq-filter
user_escalation_step() { # target → next_step (파일 없음·포맷 버전/target 불일치면 빈 값)
  local f; f="$(user_escalation_file "$1")"
  [ -f "$f" ] && jq -r --argjson v "$USER_ESCALATION_VERSION" --arg t "$1" 'if .version==$v and .target==$t then .next_step else "" end' "$f" 2>/dev/null || printf ''
}
_user_escalation_frozen_hash() { # target → 대기 중 바뀌면 안 되는 입력의 해시
  contract_fingerprint_hash "escalation-frozen-$1" 1
}
# 그 단계 절만의 해시(원장 제외) — ASK_USER 결정이 계약에 반영됐는지(발생 시점과 달라졌는지) 확인하는 용도.
_user_escalation_stage_docs_hash() { # target
  contract_fingerprint_hash "stage-docs-$1" 0
}
_user_escalation_journal_prefix_sha() { # n → 원장 앞 n 줄(각 줄 끝 개행 포함)의 sha256
  if [ "$1" -gt 0 ] && [ -f "$DECISIONS_JOURNAL" ]; then head -n "$1" "$DECISIONS_JOURNAL" | sha256_stdin; else printf '' | sha256_stdin; fi
}
# 생성과 자동 반영이 동일한 원본 blocker 투영을 사용한다.
user_escalation_review_items() { # review [action filter; empty means all]
  jq -ce --arg action "${2:-}" '[.blocking_issues[] | select($action=="" or .action==$action) | {id, tag:("escalation=" + .id), action, category, evidence_type,
    question:(if .user_question != "" then .user_question else .minimum_contract_needed end), options, basis_refs, conflict_refs, code_refs,
    reachable_scenario, impact, minimum_contract_needed, user_question}]' "$1"
}
# 에스컬레이션 기록(WAITING_USER). 합의 루프가 consensus-<target>.json 을 초기화하기 **전에** 부른다 — DEADLOCK/MAX_ROUNDS 의 마지막 실제 리뷰가 사라지지 않게.
user_escalation_record() { # target reason review round
  local f n review="$3" technical='[]' filter=""
  f="$(user_escalation_file "$1")"; n="$(contract_journal_lines)"
  [ -f "$3" ] && jq -e '(.blocking_issues|length)>0' "$3" >/dev/null 2>&1 || return 1
  local fp_editable fp_upstream fp_input fp_frozen fp_stage event_id
  event_id="$(new_invocation_id)" && [ -n "$event_id" ] || return 1
  if [ "$2" = ASK_USER ]; then
    filter=ASK_USER
    technical="$(user_escalation_review_items "$review" REVISE_DOC)" || return 1
    if [ "$(jq 'length' <<< "$technical")" -gt 0 ]; then
      # Fresh validation after the policy answer may overwrite the round file.
      # Preserve the actual, complete review, not a fabricated validator verdict.
      review="$WORK_DIR/reviews/user-escalation-$1-$event_id.json"
      cp "$3" "$review" || return 1
    fi
  fi
  fp_editable="$(consensus_editable_fingerprint "$1")" && fp_upstream="$(consensus_upstream_fingerprint "$1")" && fp_input="$(consensus_pass_fingerprint "$1")" \
    && fp_frozen="$(_user_escalation_frozen_hash "$1")" && fp_stage="$(_user_escalation_stage_docs_hash "$1")" || return 1
  user_escalation_review_items "$review" "$filter" | jq -e --argjson technical "$technical" --argjson v "$USER_ESCALATION_VERSION" --arg target "$1" --arg reason "$2" --arg review "$review" --arg round "$4" \
    --arg sha "$(sha256_stdin < "$review")" --argjson cv "$VALIDATOR_CONTRACT_VERSION" --argjson ckv "$CONSENSUS_CHECKPOINT_VERSION" \
    --arg editable "$fp_editable" --arg upstream "$fp_upstream" --arg input "$fp_input" \
    --arg eid "$event_id" --arg frozen "$fp_frozen" --arg stage "$fp_stage" --arg dl "$n" --arg dh "$(_user_escalation_journal_prefix_sha "$n")" --arg now "$(date '+%FT%T%z')" \
    '{version:$v, event_id:$eid, target:$target, reason:$reason, next_step:"WAITING_USER", review:$review, review_sha256:$sha, round:($round|tonumber),
      contract_version:$cv, checkpoint_version:$ckv,
      issues:., technical_issues:$technical,
      escalated:{editable_fingerprint:$editable, upstream_fingerprint:$upstream, input_fingerprint:$input},
      frozen_inputs_hash:$frozen, stage_docs_hash:$stage, journal_lines:($dl|tonumber), journal_prefix_sha256:$dh,
      answers:[], resolved_input_fingerprint:"", resolved_editable_fingerprint:"", recorded_at:$now, updated_at:$now}' > "$f.tmp" && mv "$f.tmp" "$f"
}

# The original review digest and exact partition are checked before using either
# the policy reply or the remaining technical claims. Older checkpoints used
# the entire review as the question set; never silently reinterpret that event.
user_escalation_partition_matches() { # target
  local f review filter=""
  f="$(user_escalation_file "$1")"; review="$(user_escalation_field "$1" .review)"
  if jq -e 'has("technical_issues") and .reason=="ASK_USER"' "$f" >/dev/null; then
    filter=ASK_USER
    user_escalation_review_items "$review" REVISE_DOC |
      jq -es --slurpfile c "$f" 'length==1 and .[0]==$c[0].technical_issues' >/dev/null || return 1
  elif jq -e '.next_step=="WAITING_USER" and (.reason!="ASK_USER" or any(.issues[]; .action!="ASK_USER"))' "$f" >/dev/null; then
    # Do not reinterpret a previous open mixed/technical event as policy.
    return 1
  fi
  user_escalation_review_items "$review" "$filter" |
    jq -es --slurpfile c "$f" 'length==1 and .[0]==$c[0].issues' >/dev/null
}
user_escalation_has_technical() { # target
  jq -e '(.technical_issues // [] | length)>0' "$(user_escalation_file "$1")" >/dev/null 2>&1
}
user_escalation_technical_context() { # target
  [ "$(user_escalation_step "$1")" = POLICY_RESOLVED ] || return 0
  # Once an independent PASS closed the technical part, future unrelated
  # revisions are fresh consensus, not a resurrection of the old blocker.
  if jq -e '.technical_verified != null' "$(user_escalation_file "$1")" >/dev/null; then return 0; fi
  [ -z "$(_user_escalation_evidence_violation "$1")" ] || return 1
  jq -c '[.technical_issues[] | {id,category,evidence_type,basis_refs,conflict_refs,code_refs,reachable_scenario,impact,minimum_contract_needed}]' "$(user_escalation_file "$1")"
}
user_escalation_mark_technical_verified() { # target, actual accepted review
  [ "$(user_escalation_step "$1")" = POLICY_RESOLVED ] || return 0
  local f sha fp
  f="$(user_escalation_file "$1")"
  sha="$(sha256_stdin < "$2")" && fp="$(consensus_pass_fingerprint "$1")" || return 1
  jq -e --arg review "$2" --arg sha "$sha" --arg fp "$fp" '.technical_verified={review:$review,review_sha256:$sha,input_fingerprint:$fp}' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}
# 근거 자체가 온전한가(WAITING_USER·USER_RESOLVED 공통): 계약·체크포인트 버전이 현재와 같고, blocker 가 있고, 가리키는 리뷰 JSON 내용이 기록 당시 그대로다.
_user_escalation_evidence_violation() { # target → 깨진 전제 한 줄(없으면 빈 출력)
  local f review; f="$(user_escalation_file "$1")"
  jq -e --argjson cv "$VALIDATOR_CONTRACT_VERSION" '.contract_version==$cv' "$f" >/dev/null 2>&1 || { echo "검증 계약 버전이 발생 당시와 다름(현재 $VALIDATOR_CONTRACT_VERSION)"; return 0; }
  jq -e --argjson ckv "$CONSENSUS_CHECKPOINT_VERSION" '.checkpoint_version==$ckv' "$f" >/dev/null 2>&1 || { echo "합의 체크포인트 포맷 버전이 발생 당시와 다름(현재 $CONSENSUS_CHECKPOINT_VERSION)"; return 0; }
  jq -e '(.issues|length)>0 and (.reason=="ASK_USER" or .reason=="DEADLOCK" or .reason=="MAX_ROUNDS_EXCEEDED")' "$f" >/dev/null 2>&1 || { echo "blocker 목록 또는 발생 사유가 유효하지 않음"; return 0; }
  review="$(user_escalation_field "$1" '.review')"
  { [ -f "$review" ] && [ "$(sha256_stdin < "$review")" = "$(user_escalation_field "$1" '.review_sha256')" ]; } || { echo "원본 리뷰 JSON($review)이 없거나 내용이 발생 당시와 다름"; return 0; }
  user_escalation_partition_matches "$1" || { echo "원본 리뷰와 질문/기술 blocker 분리가 일치하지 않는다"; return 0; }
}
# 대기 중 전제: 근거 온전 + frozen 입력 불변 + 원장은 발생 시점 내용을 prefix 로 유지(append-only).
user_escalation_premise_violation() { # target → 깨진 전제 한 줄(없으면 빈 출력)
  local v n; v="$(_user_escalation_evidence_violation "$1")"
  [ -z "$v" ] || { echo "$v"; return 0; }
  [ "$(_user_escalation_frozen_hash "$1")" = "$(user_escalation_field "$1" '.frozen_inputs_hash')" ] \
    || { case "$1" in design) echo "request 절·SRC 파일 또는 conventions.md 가 발생 시점과 다름";; *) echo "request·design·units 절·파생 feature scope·conventions.md·scope=design 결정 중 하나가 발생 시점과 다름";; esac; return 0; }
  n="$(user_escalation_field "$1" '.journal_lines')"
  { [ "$(contract_journal_lines)" -ge "$n" ] && [ "$(_user_escalation_journal_prefix_sha "$n")" = "$(user_escalation_field "$1" '.journal_prefix_sha256')" ]; } \
    || { echo "원장(decisions.jsonl)의 기존 줄이 삭제·수정됨(추가만 허용)"; return 0; }
}
# blocker id 의 답: 발생 뒤에 원장에 추가된 USER_DECISION 중 scope=<target> + link{ESCALATION, <id>} + 그 blocker 의 질문·쟁점 문구 포함 + 실제 답. 아래는 답이 아니다:
#   다른 scope / 다른 key / 질문 문구가 그 blocker 의 것과 다름(공백 차이는 무시) / 답이 꺾쇠 플레이스홀더 그대로(`<답>` 처럼 `<…>` 하나뿐인 답).
# 여러 개면 마지막 것을 쓴다. 반환값은 그 레코드의 canonical JSON(없으면 빈 출력).
user_escalation_answer_line() { # target id
  local n q found; n="$(user_escalation_field "$1" '.journal_lines')"
  [ -f "$DECISIONS_JOURNAL" ] || return 0
  q="$(jq -r --arg id "$2" '.issues[] | select(.id==$id) | .question' "$(user_escalation_file "$1")" | tr -s '[:space:]' ' ' | sed 's/^ //; s/ $//')"
  [ -n "$q" ] || return 0
  found="$(tail -n +"$((n + 1))" "$DECISIONS_JOURNAL" | jq -c --arg t "$1" --arg id "$2" --arg q "$q" '
    select(.type == "USER_DECISION" and .scope == $t and .link.kind == "ESCALATION" and .link.key == $id)
    | select(.answer | gsub("^\\s+|\\s+$"; "") | test("^<[^<>]*>$") | not)
    | select(.question | gsub("\\s+"; " ") | contains($q))' | tail -n 1)" || return 1
  [ -n "$found" ] || return 0
  feature_contract canon /dev/stdin <<< "$found"
}
user_escalation_unanswered() { # target → 답 없는 blocker id, 한 줄 하나
  local id
  while IFS= read -r id; do [ -n "$(user_escalation_answer_line "$1" "$id")" ] || printf '%s\n' "$id"; done < <(user_escalation_field "$1" '.issues[].id')
}
# ASK_USER 는 정책 선택이므로 그 선택이 계약 정본의 단계 절(design: request·design 절 / impl: implementation·approach·units 절)에 반영돼야 한다 — 발생 시점과 그 절이 같으면 수리하지 않는다.
# (사용자가 A 를 골랐는데 문서에는 B 가 남은 채 다음 단계로 가는 것을 막는 최소 검사다. 변경 '여부'만 본다 — 내용 일치까지 증명하지는 않으며 검증자를 다시 부르지도 않는다.)
# DEADLOCK/MAX_ROUNDS 는 검증자 요구의 기각이 문서 변경 없이 성립하므로 요구하지 않는다. stage_docs_hash 가 없는 옛 체크포인트도 요구하지 않는다.
user_escalation_docs_synced() { # target
  [ "$(user_escalation_field "$1" '.reason')" = ASK_USER ] || return 0
  local h; h="$(user_escalation_field "$1" '.stage_docs_hash // ""')"
  [ -z "$h" ] || [ "$(_user_escalation_stage_docs_hash "$1")" != "$h" ]
}
# 사용자 답 수리: 전제(위)와 모든 blocker 의 답을 다시 확인한 뒤, 답 줄과 지금의 입력 지문을 고정하고 USER_RESOLVED 로. 반환: 0 수리, 2 답 없는 blocker 있음, 1 전제 무효/기록 실패.
# 수리 지문은 여기서만 쓴다 — 문서가 바뀌었다는 사실이나 [USER-QUESTION] 줄이 하나 늘었다는 사실만으로는 수리되지 않는다.
user_escalation_accept() { # target
  local f id answers='[]'; f="$(user_escalation_file "$1")"
  [ "$(user_escalation_step "$1")" = WAITING_USER ] || return 1
  [ -z "$(user_escalation_premise_violation "$1")" ] || return 1
  [ -z "$(user_escalation_unanswered "$1")" ] || return 2
  user_escalation_docs_synced "$1" || return 2
  while IFS= read -r id; do
    answers="$(jq -c --arg id "$id" --argjson rec "$(user_escalation_answer_line "$1" "$id")" '. + [{id:$id, decision:$rec.id}]' <<< "$answers")" || return 1
  done < <(user_escalation_field "$1" '.issues[].id')
  local fp_input fp_editable
  fp_input="$(consensus_pass_fingerprint "$1")" && fp_editable="$(consensus_editable_fingerprint "$1")" || return 1
  jq --argjson answers "$answers" --arg fp "$fp_input" --arg editable "$fp_editable" --arg now "$(date '+%FT%T%z')" \
    '(.technical_issues // []) as $tech | .next_step=(if ($tech | length)>0 then "POLICY_RESOLVED" else "USER_RESOLVED" end) | .answers=$answers | .resolved_input_fingerprint=$fp | .resolved_editable_fingerprint=$editable | .resolved_at=$now | .updated_at=$now' \
    "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}
# 수리된 근거가 변조 없이 남아 있는가(현재 입력과 같은지는 보지 않는다 — 구현 후 DOC_GAP 체인의 밑바탕 검사용. doc_gap_base_consensus_valid 의 PASS 검사와 같은 수준).
user_escalation_intact() { # target
  [ "$(user_escalation_step "$1")" = USER_RESOLVED ] || return 1
  [ -z "$(_user_escalation_evidence_violation "$1")" ] || return 1
  jq -e '.resolved_input_fingerprint != "" and (.answers|length)==(.issues|length)' "$(user_escalation_file "$1")" >/dev/null 2>&1
}
# 현재 입력에 대해 유효한 사용자 수리가 있는가: USER_RESOLVED + 근거 온전 + 수리 시점에 고정한 입력 지문 == 현재 PASS 지문(문서·target 범위 사용자 결정·범위·conventions 전부).
user_escalation_resolved_current() { # design | impl
  user_escalation_intact "$1" || return 1
  [ "$(user_escalation_field "$1" '.resolved_input_fingerprint')" = "$(consensus_pass_fingerprint "$1")" ]
}
# 전제가 깨진 에스컬레이션은 지우지 않고 SUPERSEDED 로 남긴다(근거 보존). 그 뒤는 정상 재합의다.
user_escalation_supersede() { # target why
  local f; f="$(user_escalation_file "$1")"
  jq --arg why "$2" --arg now "$(date '+%FT%T%z')" '.superseded_from=.next_step | .next_step="SUPERSEDED" | .superseded_reason=$why | .updated_at=$now' "$f" > "$f.tmp" && mv "$f.tmp" "$f"
}
# 사용자 보고문: blocker 마다 id·쟁점·선택지·근거 + 끝에 답을 기록하는 명령과 입력(decision_record_guide).
user_escalation_report() { # target
  local open
  open="$(user_escalation_unanswered "$1" | jq -Rsc 'split("\n") | map(select(length > 0))')" || return 1
  jq -r --argjson open "$open" '.issues[] | .id as $id | select($open | index($id)) | "  [\(.id)] (\(.action)) \(.question)" + (if (.options|length)>0 then "\n      선택지: \(.options | join(" | "))" else "" end)
    + "\n      근거: \((.basis_refs + .conflict_refs + .code_refs) | join(", "))"' "$(user_escalation_file "$1")"
  printf '  %s\n' "$(decision_record_guide ESCALATION "$1")"
}
# A technical budget/logic stop is not a question event and cannot be
# satisfied by inventing USER_DECISION rows. An unchanged retry costs zero.
consensus_technical_file() { printf '%s/consensus-technical-%s.json' "$WORK_DIR" "$1"; }
consensus_technical_current() { # target
  local f fp
  f="$(consensus_technical_file "$1")"
  [ -f "$f" ] || return 1
  fp="$(consensus_pass_fingerprint "$1")" || return 1
  jq -e --arg fp "$fp" --argjson rounds "${MAX_SPEC_ROUNDS:-1}" --argjson repair "${MAX_SPEC_TECHNICAL_REPAIR_ROUNDS:-1}" '
    .input_fingerprint==$fp and .round_budget==$rounds and .repair_budget==$repair' "$f" >/dev/null
}
consensus_technical_stop() { # target reason review round
  local f fp sha
  f="$(consensus_technical_file "$1")"
  fp="$(consensus_pass_fingerprint "$1")" && sha="$(sha256_stdin < "$3")" || return 1
  jq -n --arg t "$1" --arg reason "$2" --arg review "$3" --arg sha "$sha" --arg fp "$fp" \
    --argjson round "$4" --argjson rounds "${MAX_SPEC_ROUNDS:-1}" --argjson repair "${MAX_SPEC_TECHNICAL_REPAIR_ROUNDS:-1}" \
    '{version:1,target:$t,reason:$reason,review:$review,review_sha256:$sha,input_fingerprint:$fp,round:$round,round_budget:$rounds,repair_budget:$repair}' \
    > "$f.tmp" && mv "$f.tmp" "$f"
}
consensus_technical_report() { # target
  local f review sha
  f="$(consensus_technical_file "$1")"
  review="$(jq -r '.review' "$f")" && sha="$(jq -r '.review_sha256' "$f")" || return 1
  [ -f "$review" ] && [ "$(sha256_stdin < "$review")" = "$sha" ] || return 1
  jq -r '"기술 합의 중단 (" + .reason + "): " + .review + " — 실제 정책 선택이 아닌 기술 blocker. 정본에 맞는 수정 또는 명시적인 추가 검증 예산이 필요하며, 같은 입력의 자동 재호출/사용자 답 위조 없음."' "$f"
}
# 다음 단계로 가도 되는 합의 단계 상태: 검증자 PASS 가 현재 입력에 유효하거나, 사용자가 에스컬레이션의 모든 blocker 를 결정한 수리 지문이 현재 입력과 같다.
consensus_stage_accepted() { consensus_pass_current "$1" || user_escalation_resolved_current "$1"; } # design | impl
# 그 단계의 다음 합의 동작(합의 루프가 쓰는 판정 함수를 같은 순서로 조합한다 — 계획·미리 보기·결과의 다음 줄이 실제 실행과 어긋나지 않게):
#   ACCEPTED | VALIDATOR | WAITS_FOR_ANSWERS | RESOLVES_WITHOUT_VALIDATOR | GAP_PATH(impl) | RESUME_ROLE_UNDETERMINED | NOT_STARTED
#   DESIGNER_PENDING 체크포인트의 첫 역할은 합의 루프가 리뷰·스냅샷·지문·native 요청으로 그 자리에서 정한다 — 여기서 고르지 않는다.
#   gap-closed: DOC_GAP 체크포인트가 닫힌 뒤(SUPERSEDE_DOC_GAP 적용 뒤)의 impl 값 — doc_gap_pending·doc_gap_resolved_current 를 보지 않는다.
consensus_next_action() { # design | impl [gap-closed]
  local t="$1" gap=1 step
  [ "${2:-}" != gap-closed ] || gap=0
  if [ "$t" = impl ] && [ "$gap" = 1 ] && doc_gap_pending; then echo GAP_PATH; return 0; fi
  if consensus_stage_accepted "$t" || { [ "$t" = impl ] && [ "$gap" = 1 ] && doc_gap_resolved_current; }; then echo ACCEPTED; return 0; fi
  if consensus_technical_current "$t"; then echo TECHNICAL_STOP; return 0; fi
  if [ "$(user_escalation_step "$t")" = WAITING_USER ]; then
    if [ -n "$(user_escalation_premise_violation "$t")" ]; then echo VALIDATOR
    elif [ -n "$(user_escalation_unanswered "$t")" ] || ! user_escalation_docs_synced "$t"; then echo WAITS_FOR_ANSWERS
    elif user_escalation_has_technical "$t"; then echo VALIDATOR
    else echo RESOLVES_WITHOUT_VALIDATOR; fi
    return 0
  fi
  [ -f "$WORK_DIR/consensus-$t.json" ] || { echo NOT_STARTED; return 0; }
  step="$(jq -r '.next_step // ""' "$WORK_DIR/consensus-$t.json")" || return 1
  if [ "$step" = DESIGNER_PENDING ]; then echo RESUME_ROLE_UNDETERMINED; else echo VALIDATOR; fi
}

# ---------- 합의 단계 사용자 에스컬레이션 안내 ----------
consensus_failure_note() { [ ! -s "$WORK_DIR/consensus-failure.txt" ] || printf ' — %s' "$(cat "$WORK_DIR/consensus-failure.txt")"; }   # 합의 루프가 이번 실행에 남긴 실패 사유
# 합의 루프가 exit 2 로 돌아왔을 때의 NEED_USER detail. 사용자 에스컬레이션(WAITING_USER)이면 답 없는 blocker 를 채운 --record-decision 입력을 끝에 준다.
# 그 외 exit 2(DESIGNER_SCOPE_VIOLATION 등)는 에스컬레이션 체크포인트가 없으므로 state.json 을 보라는 안내만 한다.
escalation_detail() { # target docs
  if [ "$(user_escalation_step "$1")" != WAITING_USER ]; then printf '%s' "$WORK_DIR/state.json 의 status 와 사유를 확인$(jq -r '.detail // empty | " — " + .' "$WORK_DIR/state.json")"; return 0; fi
  local unanswered open_questions
  unanswered="$(user_escalation_unanswered "$1" | paste -sd, -)"
  open_questions="$(jq -r --arg ids "$unanswered" '
    ($ids | split(",")) as $open |
    [.issues[] | .id as $id | select($open | index($id)) |
       "[\(.id)] (\(.action)) \(.question)" + (if (.options|length)>0 then " (options: \(.options|join(" | ")))" else "" end)]
      | join(" ; ")' "$(user_escalation_file "$1")")"
  local resume_note="모든 답이 반영되면 USER_RESOLVED로 재개한다(검증자 PASS 아님)."
  ! user_escalation_has_technical "$1" || resume_note="정책 답 반영 후 남은 REVISE_DOC을 독립 재검증한다(사용자 답으로 기술 검증을 대체하지 않는다)."
  printf '%s' "사용자 결정이 최종이다. $resume_note 답 없는 blocker: ${unanswered:-없음}.$(user_escalation_docs_synced "$1" || printf ' 계약 미반영: %s 가 발생 시점과 같다 — ASK_USER 의 선택을 반영해야 한다.' "$2") 항목: ${open_questions:-없음}.$([ -z "$unanswered" ] || printf ' %s' "$(decision_record_guide ESCALATION "$1")")"
}
consensus_exit0_note() { # target — exit 0 이 검증자 PASS 인지 사용자 수리인지 로그에 남긴다(둘은 다른 provenance)
  [ "$(jq -r '.status // ""' "$WORK_DIR/state.json" 2>/dev/null)" != USER_RESOLVED ] \
    || log "$1 단계: 사용자 수리(USER_RESOLVED, $(user_escalation_field "$1" '.reason'), blocker $(user_escalation_field "$1" '[.issues[].id] | join(",")')) — 검증자 PASS 아님, $(user_escalation_file "$1")"
}
