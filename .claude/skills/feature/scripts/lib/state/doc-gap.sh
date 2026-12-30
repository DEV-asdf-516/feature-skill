#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/state/doc-gap.sh
# 구현 후 DOC_GAP 재개 체크포인트.
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# (분리 전 config.sh 기준 2052–2583)
# =============================================================

# =============================================================
# 구현 후 DOC_GAP 재개 체크포인트 — $WORK_DIR/doc-gap-resume.json
#   impl consensus 는 최초 워커 진입 전의 사전 게이트다. 그 뒤 워커(unit)·리뷰어·review-gap 워커가 발견한 DOC_GAP/USER_DECISION 은
#   unit의 확정된 계약 원문은 구현 메모로 전달한다. 나머지 질문은 사용자 답과 정본 DEC를 확인한 뒤 검증자·디자이너 없이 워커 → 리뷰로 간다.
#   사용자 결정이 그 gap 의 최종 결정이며 validator PASS 와는 다른 provenance 다 — consensus-impl.json 을 위조하거나 PASS 지문을 덮어쓰지 않는다.
#   대신 이 파일이 "이미 PASS 한 impl 계약(base_consensus_review) + 사용자가 답한 gap + 동기화된 DEC" 의 지문(resolved_impl_fingerprint)을 들고,
#   러너는 consensus_pass_current impl 이 stale 이어도 그 지문이 현재 입력과 같으면 impl 단계로 되돌리지 않는다(impl_docs_accepted).
#   next_step: WAITING_USER(사용자 답 전 — 모델 호출 0회) → WORKER_PENDING(답·동기화·source tree 확인 + 리뷰 gap 이면 완료 unit 사전 검사 통과) → REVIEW_PENDING(review-gap 워커 완료) → RESOLVED.
#   gaps[].paths 는 그 gap 의 구조화된 파일 경로(워커 undecided 의 paths / 리뷰 issue 의 code_refs), gaps[].location 은 표시용 원문이다. unit 연결 판정은 paths 만 쓴다(doc_gap_links).
#     paths 는 덧붙인 필드라 포맷 버전은 그대로다 — paths 가 없는 옛 기록은 doc_gap_links 의 제한된 legacy 해석으로 읽는다.
#   gaps[].key(= gaps[].tag) 는 gap key 다 — 답 USER_DECISION 의 link.key, 정본 DEC 의 resolved_gap_refs 가 이 값을 그대로 쓴다(design 4.7·4.11).
#     리뷰어 issue  → link REVIEW_ISSUE, key <issue id>          워커 undecided → link WORKER_GAP, key <unit id | review-gap>#<n>
#     기록 시점에 그 key 가 이미 쓰였으면 "@2", "@3" … 이 붙는다(_doc_gap_unique_tags) — 다른 리뷰의 같은 issue id·다시 1 부터인 워커 번호가 앞 gap 과 섞이지 않는다.
#     gaps[].issue 는 원래 id(리뷰 issue id / <unit|review-gap>#<n>), gaps[].link_kind 는 답이 달 link.kind 다.
#   prior_gaps[] 는 이 체크포인트 이전에 해결된 gap 의 기록이다(원본 origin/review/review_sha256/attempt/round/unit_id, key·tag·질문·위치, 사용자 답 레코드, 그 해결의 입력 지문).
#     해결 사슬이 유효한 동안(doc_gap_resolved_current) 새 gap 기록이 앞 기록을 이어 붙인다. 필드는 덧붙이기만 했으므로 포맷 버전은 그대로다(없는 필드는 빈 값으로 읽는다).
#   review_sha256 은 기록 시점 리뷰 JSON 의 내용 해시, worker_run 은 review-gap 워커 실행 기록이다(아래 doc_gap_worker_identity).
#   답은 원장의 USER_DECISION(scope=impl, link 가 그 gap 의 kind·key, 비어 있지 않고 플레이스홀더가 아닌 답 — 여러 개면 마지막)이다(doc_gap_answer_line).
#   v2: md 해시 대신 gap 기록 때의 정본 스냅샷(contract_base = doc-gap-contract-base.json, contract_base_sha)과 원장 prefix(journal_lines·journal_prefix_sha256)를 든다.
# =============================================================
DOC_GAP_RESUME="$WORK_DIR/doc-gap-resume.json"
DOC_GAP_RESUME_VERSION=2
DOC_GAP_CONTRACT_BASE="$WORK_DIR/doc-gap-contract-base.json"
# 범위 확장의 기준 지문: 실행 projection 원본 두 개(구현 단위 manifest·피처 범위). 계약 정본의 해결 범위는 gap-sync 가 본다.
_doc_gap_manifests_hash() { _fingerprint_files "$WORK_DIR/implementation-units.json" "$WORK_DIR/feature-scope.json" | sha256_stdin; }
_doc_gap_journal_prefix_sha() { # n → 원장 앞 n 줄의 해시
  # n=0(gap 기록 시점에 원장이 비어 있음)은 빈 prefix 다 — BSD head 는 -n 0 을 오류로 거부하므로 따로 다룬다(해시는 빈 입력의 것으로 같다)
  if [ "$1" -eq 0 ]; then printf '' | sha256_stdin; elif [ -f "$DECISIONS_JOURNAL" ]; then head -n "$1" "$DECISIONS_JOURNAL" | sha256_stdin; else printf 'MISSING'; fi
}
_doc_gap_journal_prefix_ok() {
  local n; n="$(doc_gap_field '.journal_lines')"
  [ "$(contract_journal_lines)" -ge "$n" ] && [ "$(_doc_gap_journal_prefix_sha "$n")" = "$(doc_gap_field '.journal_prefix_sha256')" ]
}
source "$(dirname "${BASH_SOURCE[0]}")/doc-gap/evidence.sh" || return $?

# 해결 범위 검사: 정본 변경이 전부 현재 gap key 를 가진 DEC 의 추가·수정이고(그 밖의 절·삭제는 범위 밖), 원장은 기록 시점 내용을 prefix 로 유지(append-only). 0 = OK, 1 = 범위 밖 변경.
#   승계된 확장 기록의 사슬이 끊겼으면(_doc_gap_ext_chain_ok) 어느 경우든 범위 밖이다.
doc_gap_resolution_scope_ok() {
  _doc_gap_ext_chain_ok || return 1
  _doc_gap_journal_prefix_ok || return 1
  doc_gap_evidence_valid || return 1
  _doc_gap_sync_json | jq -e 'all(.violations[]; .rule != "DOC_GAP_SCOPE_EXCEEDED")' >/dev/null
}

source "$(dirname "${BASH_SOURCE[0]}")/doc-gap/record.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/doc-gap/paths.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/doc-gap/diagnosis.sh" || return $?
source "$(dirname "${BASH_SOURCE[0]}")/doc-gap/review.sh" || return $?

doc_gap_field() { jq -r "$1" "$DOC_GAP_RESUME"; }
doc_gap_next_step() { [ -f "$DOC_GAP_RESUME" ] && jq -r --argjson v "$DOC_GAP_RESUME_VERSION" 'if .version==$v then .next_step else "" end' "$DOC_GAP_RESUME" || printf ''; }
doc_gap_pending() { case "$(doc_gap_next_step)" in WAITING_USER|WORKER_PENDING|REVIEW_PENDING) return 0;; *) return 1;; esac; }
doc_gap_set_step() { # next_step [source_tree]
  jq --arg s "$1" --arg t "${2:-}" --arg now "$(date '+%FT%T%z')" '.next_step=$s | (if $t != "" then .source_tree=$t else . end) | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
# 상위 계약이 정상 재합의로 다시 확정되면(새 impl PASS / 새 사용자 수리) 그 전 문서 위에서 기록된 pending gap 은 더 이상 재개 대상이 아니다.
# 지우지 않고 SUPERSEDED 로 남긴다(근거 보존) — doc_gap_pending·doc_gap_resolved_current 모두 false 가 되고, 그 unit 은 변경 계약(CHANGED CONTRACT)으로 다시 돈다.
doc_gap_supersede() { # why
  jq --arg why "$1" --arg now "$(date '+%FT%T%z')" '.superseded_from=.next_step | .next_step="SUPERSEDED" | .superseded_reason=$why | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
# gap key 의 답: 원장의 USER_DECISION 중 scope=impl + link(WORKER_GAP|REVIEW_ISSUE)의 key 가 그 gap key + 실제 답(빈 답·`<…>` 하나뿐인 플레이스홀더는 답이 아니다).
# 여러 개면 마지막 것을 쓴다. 반환값은 그 레코드의 canonical JSON(없으면 빈 출력).
doc_gap_answer_line() { # gap key
  local found
  [ -f "$DECISIONS_JOURNAL" ] || return 0
  found="$(jq -c --arg k "$1" 'select(.type == "USER_DECISION" and .scope == "impl" and (.link.kind == "WORKER_GAP" or .link.kind == "REVIEW_ISSUE") and .link.key == $k)
    | select(.answer | gsub("^\\s+|\\s+$"; "") | (. == "" or test("^<[^<>]*>$")) | not)' "$DECISIONS_JOURNAL" | tail -n 1)" || return 1
  [ -n "$found" ] || return 0
  feature_contract canon /dev/stdin <<< "$found"
}
doc_gap_unanswered() { # → 답 없는 gap 의 tag, 한 줄 하나
  local tag
  while IFS= read -r tag; do [ -n "$(doc_gap_answer_line "$tag")" ] || printf '%s\n' "$tag"; done < <(doc_gap_field '.gaps[] | select(.resolution == null) | .tag')
}
# 모든 gap key 가 기록 뒤 추가·수정된 DEC 의 resolved_gap_refs 에 덮였는가(범위 밖 변경은 doc_gap_resolution_scope_ok 가 따로 본다)
doc_gap_approach_synced() { _doc_gap_sync_json | jq -e 'all(.violations[]; .rule != "DOC_GAP_UNSYNCED")' >/dev/null; }
doc_gap_source_unchanged() { [ "$(snapshot_worktree_tree)" = "$(doc_gap_field '.source_tree')" ]; }
# 체크포인트의 밑바탕이 실제 impl consensus PASS 인가: base_consensus_review 가 지금 consensus-impl.json(포맷·계약 버전·target·PASS)이 가리키는
# 그 round 의 리뷰이고, 그 PASS 의 입력 지문(base_pass_fingerprint)이 체크포인트에 그대로이며, 리뷰 파일이 현재 계약의 실제 PASS 다.
# 밑바탕이 합의 단계 사용자 수리(base_kind=USER_RESOLVED)면 PASS 대신 그 수리 체크포인트가 온전하고(계약 버전·리뷰 내용 해시·답 수), 기록된 리뷰·수리 지문이 그대로여야 한다.
# base_kind 가 없는 옛 체크포인트는 PASS 밑바탕으로 본다.
doc_gap_base_consensus_valid() {
  local ck="$WORK_DIR/consensus-impl.json"
  if [ "$(doc_gap_field '.base_kind // "PASS"')" = USER_RESOLVED ]; then
    user_escalation_intact impl || return 1
    [ "$(user_escalation_field impl '.review')" = "$(doc_gap_field '.base_consensus_review')" ] || return 1
    [ -n "$(doc_gap_field '.base_pass_fingerprint')" ] && [ "$(user_escalation_field impl '.resolved_input_fingerprint')" = "$(doc_gap_field '.base_pass_fingerprint')" ]
    return
  fi
  [ -f "$ck" ] || return 1
  jq -e --argjson v "$VALIDATOR_CONTRACT_VERSION" --argjson cv "$CONSENSUS_CHECKPOINT_VERSION" \
    '.version==$cv and .target=="impl" and .contract_version==$v and .next_step=="PASS"' "$ck" >/dev/null 2>&1 || return 1
  [ "$(jq -r '.review // ""' "$ck")" = "$(doc_gap_field '.base_consensus_review')" ] || return 1
  [ -n "$(doc_gap_field '.base_pass_fingerprint')" ] && [ "$(jq -r '.input_fingerprint // ""' "$ck")" = "$(doc_gap_field '.base_pass_fingerprint')" ] || return 1
  [ "$(doc_gap_field '.base_consensus_review')" = "$WORK_DIR/reviews/validator-impl-round-$(printf '%02d' "$(doc_gap_field '.base_consensus_round')").json" ] || return 1
  valid_spec_pass_review "$(doc_gap_field '.base_consensus_review')"
}
# 사용자 답 수리: 답·approach 동기화·source tree 는 호출자가 확인했다. 수리는 세 단계다 — ① 사전 조건(doc_gap_accept_precheck) ② 리뷰 gap 이면 stale unit 사전 검사
# (doc_gap_repair_preflight — 체크포인트를 바꾸지 않는다) ③ 확정(doc_gap_accept). 지문을 먼저 고정하고 unit 을 검사하면, 검사 실패 뒤 사용자가 안내대로 문서를 고쳐도
# 이미 고정된 지문과 달라 재시도할 수 없다(feature 073). 그래서 ①·② 가 전부 통과한 뒤에만 ③ 이 한 번의 tmp+mv 로 지문과 단계를 함께 쓴다.
# precheck: 해결 범위(frozen 문서 불변·decisions append-only)·답 존재·밑바탕 PASS. 반환: 0 통과, 2 해결 범위 밖 변경, 1 밑바탕 무효. 상태를 바꾸지 않는다.
doc_gap_accept_precheck() {
  doc_gap_base_consensus_valid || return 1
  doc_gap_resolution_scope_ok || return 2
  [ -z "$(doc_gap_unanswered)" ] || return 2
}
# 확정: 지금의 impl 입력 지문(문서 + [scope=impl] 결정)을 사용자 해결 provenance 로 고정하고 WORKER_PENDING 으로. 인자를 주면(사전 검사가 본 지문) 지금의 지문과 같을 때만 쓴다.
# 반환: 0 수리, 2 해결 범위 밖 변경, 3 사전 검사 뒤 입력이 바뀜(체크포인트 불변), 1 밑바탕 무효/기록 실패.
doc_gap_accept() { # [사전 검사가 본 지문]
  local fp
  doc_gap_accept_precheck || return $?
  fp="$(consensus_pass_fingerprint impl)" || return 1
  [ -z "${1:-}" ] || [ "$1" = "$fp" ] || return 3
  jq --arg fp "$fp" --arg now "$(date '+%FT%T%z')" '.resolved_impl_fingerprint=$fp | .next_step="WORKER_PENDING" | .updated_at=$now' \
    "$DOC_GAP_RESUME" > "$DOC_GAP_RESUME.tmp" && mv "$DOC_GAP_RESUME.tmp" "$DOC_GAP_RESUME"
}
# 범위 확장은 책임이 달라 따로 둔다. 고정된 피처는 자기 버전의 모듈을 써야 하므로 cwd 가 아니라 이 파일 위치에서 찾는다
source "$(dirname "${BASH_SOURCE[0]}")/doc-gap/scope-extension.sh" || return $?

# 사용자 해결 provenance 가 현재 입력에 유효한가 — 다섯 가지를 모두 만족할 때만 true(어느 하나라도 깨지면 일반 impl 재합의로 돌아간다):
#   ① 활성 체크포인트(포맷 버전, 수리된 단계 WORKER_PENDING/REVIEW_PENDING/RESOLVED, 수리 지문 존재)
#   ② 밑바탕이 실제 impl consensus PASS(doc_gap_base_consensus_valid)
#   ③ 모든 pending gap 에 사용자 답이 지금도 존재
#   ④ 해결 범위 안의 변경뿐(frozen 문서 불변, decisions append-only)
#   ⑤ 수리 시점에 고정한 impl 입력 지문 == 현재 impl 입력 지문(그 뒤 approach/decisions 를 또 고쳤으면 무효)
# 정본의 DEC 가 바뀌었다는 사실만으로는 어느 조건도 만족하지 않는다 — 수리 지문은 doc_gap_accept 만 쓴다(사전 검사의 후보 파일은 그 호출 안에서만 읽힌다).
doc_gap_resolved_current() {
  [ -f "$DOC_GAP_RESUME" ] || return 1
  jq -e --argjson v "$DOC_GAP_RESUME_VERSION" '.version==$v and (.next_step=="WORKER_PENDING" or .next_step=="REVIEW_PENDING" or .next_step=="RESOLVED") and .resolved_impl_fingerprint!=""' \
    "$DOC_GAP_RESUME" >/dev/null 2>&1 || return 1
  doc_gap_base_consensus_valid || return 1
  [ -z "$(doc_gap_unanswered)" ] || return 1
  doc_gap_resolution_scope_ok || return 1
  [ "$(doc_gap_field '.resolved_impl_fingerprint')" = "$(consensus_pass_fingerprint impl)" ]
}
# 워커 이상으로 가도 되는 impl 문서 상태: 최초 validator PASS 가 현재 입력에 유효하거나, impl 합의 에스컬레이션의 사용자 수리(USER_RESOLVED)가 현재 입력에 유효하거나,
# 그 둘 중 하나 위에 사용자가 구현 후 gap 을 해결한 지문이 현재 입력과 같다.
impl_docs_accepted() { consensus_stage_accepted impl || doc_gap_resolved_current; }
# 사용자 보고문: gap 마다 key·질문·선택지·근거/코드 위치·영향 + 끝에 답을 기록하는 명령과 입력(decision_record_guide).
doc_gap_report() {
  local open
  open="$(doc_gap_unanswered | jq -Rsc 'split("\n") | map(select(length > 0))')" || return 1
  jq -r --argjson open "$open" '.gaps[] | .key as $id | select($open | index($id)) | "  [\(.key)] \(.question)\n      선택지: \(.options | join(" | "))\n      근거·코드: \(.refs | join(", "))\n      영향: \(.impact)\n      단일 레코드의 DEC와 참조는 --apply-decision이 반영한다"' "$DOC_GAP_RESUME"
  printf '  %s\n' "$(decision_record_guide DOC_GAP)"
}
# Keep the final stop detail on the same unanswered set as the readable report.
doc_gap_open_detail() {
  local open
  open="$(printf '%s\n' "$1" | jq -Rsc 'split("\n") | map(select(length > 0))')" || return 1
  jq -r --argjson open "$open" '[.gaps[] | .tag as $tag | select($open | index($tag)) |
    "[\(.key)] \(.question) (options: \(.options|join(" | ")); link: \(.link_kind) \(.key))"] | join(" ; ")' "$DOC_GAP_RESUME"
}
doc_gap_wait_detail() {
  local keys guide fixes=""
  keys="$(doc_gap_unanswered)" || return 1
  guide="$(doc_gap_scope_extension_hint)" || return 1
  [ -n "$guide" ] || guide=" $(decision_record_guide DOC_GAP)"
  if [ "$(doc_gap_field .origin)" = review ]; then
    fixes="$(jq -r '[.issues[] | select(.action=="FIX_CODE") | .id] | join(",")' "$(doc_gap_field .review)")" || return 1
  fi
  printf '답 없는 gap: %s. %s%s.%s' "$(printf '%s' "$keys" | paste -sd, -)" "$(doc_gap_open_detail "$keys")" \
    "${fixes:+. 같은 리뷰의 FIX_CODE $fixes 도 review-gap 워커가 처리한다}" "$guide"
}
# review-gap 워커 프롬프트 블록: pending gap + 원장의 사용자 결정(질문·선택지·답 원문).
doc_gap_prompt_block() {
  local tag
  jq -r '.gaps[] | "- gap \(.key) (\(.location)): \(.question)\n  options: \(.options | join(" | "))"' "$DOC_GAP_RESUME"
  printf '\nUser decisions (decisions.jsonl):\n'
  while IFS= read -r tag; do doc_gap_answer_line "$tag" | jq -r '"- [\(.link.key)] question: \(.question)\n  options: \((.options // []) | join(" | "))\n  answer: \(.answer)"'; done < <(doc_gap_field '.gaps[].tag')
  # 같은 리뷰에서 앞서 해결된 미결정(review-gap 워커가 새 미결정을 내 다시 도는 경우): 이번 체크포인트의 gap 은 워커 미결정뿐이므로 리뷰 DOC_GAP 의 결정을 함께 싣는다
  jq -r --arg r "$(doc_gap_field '.review // ""')" '
    [(.prior_gaps // [])[] | select($r != "" and (.review // "") == $r and (.answer // "") != "")]
    | if length > 0 then "\nItems decided earlier for the same review (still valid — decisions.jsonl):", (.[] | "- gap \(.key) (\(.location)): \(.question)\n  answer: \(.answer | fromjson | .answer)") else empty end' "$DOC_GAP_RESUME"
}
