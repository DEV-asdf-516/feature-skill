#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/state/review-resolution.sh
# 구현 리뷰 DEADLOCK/MAX_ROUNDS 의 사용자 리뷰 결정(FIX/DISPUTE/CONTRACT_CHANGE/STOP):
#   대기 기록(review-escalation-resume.json) · 결정 원장(review-resolutions.jsonl) · 새 리뷰 attempt 연결 · 편집 역할 변조 가드.
# 리뷰 결정은 계약 결정이 아니다 — 원장(decisions.jsonl)·계약 정본·manifest 를 쓰지 않으므로 합의·unit 계약 지문에 들어가지 않는다.
# v2: snapshot.contract.review_docs 의 키가 계약 정본(feature-contract)·원장 사용자 결정(decisions#USER_DECISION)·conventions.md 다(design 4.10).
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# =============================================================
REVIEW_ESCALATION_VERSION=2
REVIEW_RESOLUTION_INPUT_VERSION=1
REVIEW_ESCALATION="$WORK_DIR/review-escalation-resume.json"
REVIEW_RESOLUTIONS="$WORK_DIR/review-resolutions.jsonl"
REVIEW_RESOLUTION_GUARD="$WORK_DIR/review-resolution.guard.json"
REVIEW_RESOLUTION_TEMPLATE="$WORK_DIR/review-resolution.template.json"
REVIEW_RESOLUTION_LINK="review-resolution-link.json"
REVIEW_RESOLUTION_FIXER_INPUT="review-resolution-fixer-input.json"
REVIEW_RESOLUTION_CARRY="review-resolution-carry.json"
REVIEW_RESOLUTION_ACTIONS='["FIX","DISPUTE","CONTRACT_CHANGE","STOP","ACCEPT_CURRENT"]'
REVIEW_RESOLUTION_ACTION_HINT='FIX|DISPUTE|CONTRACT_CHANGE|STOP|ACCEPT_CURRENT'
USER_ACCEPTANCE="$WORK_DIR/user-acceptance.json"
USER_ACCEPTANCE_VERSION=1

# next_step: WAITING_USER → RESOLVED(FIX/DISPUTE 수용) → CONSUMED(새 attempt 에 연결) / CONTRACT_CHANGE_PENDING → SUPERSEDED / SUPERSEDED
#   / ACCEPTED(ACCEPT_CURRENT — 사용자가 리뷰 승인 없이 지금 코드를 수용했다. 종료 상태: 새 리뷰·수정자·attempt 로 잇지 않는다)
# 파일이 있는데 JSON 객체 하나가 아니거나, 버전·상태·공통 필드·상태별 필드가 기록 형식과 다르면 CORRUPT — 대기 없음으로 읽으면 결정 없이 유료 리뷰로 넘어간다.
review_escalation_step() {
  [ -f "$REVIEW_ESCALATION" ] || return 0
  jq -ser --argjson v "$REVIEW_ESCALATION_VERSION" '
    def str: type == "string" and length > 0;
    def num: type == "number";
    def ids: type == "array" and all(.[]; type == "string");
    def obj: type == "object";
    def issue: obj and (.id | str) and (.category | str) and (.required_outcome | str) and (.code_refs | ids) and (.allowed_actions | ids);
    def snapshot: obj
      and (.source | obj and (.approval_fingerprint | str) and (.index_fingerprint | str))
      and (.units_hash | str)
      and (.contract | obj and (.design_pass_fingerprint | str) and (.impl_pass_fingerprint | str)
           and (.review_docs | obj and length > 0 and all(.[]; type == "string")))
      and (.versions | obj and (.reviewer_contract | num) and (.review_checkpoint | num));
    def resolution: obj and (.seq | num) and (.resolution_sha256 | str) and (.outcome as $o | ["FIX","DISPUTE","CONTRACT_CHANGE","ACCEPT_CURRENT"] | index([$o])) != null
      and (.fix_ids | ids) and (.dispute_ids | ids) and (.contract_change_ids | ids) and ((.accept_ids // []) | ids) and (.accepted_at | str);
    if length != 1 or (.[0] | type) != "object" then error("not one object") else .[0] end
    | .next_step as $s
    | (.version == $v
       and (["WAITING_USER","RESOLVED","CONSUMED","CONTRACT_CHANGE_PENDING","SUPERSEDED","ACCEPTED"] | index([$s])) != null
       and (.escalation_id | str) and (.feature_id | type == "string") and (.reason | str)
       and (.attempt | num) and (.round | num) and (.review | str) and (.review_sha256 | str) and (.tree | type == "string")
       and (.issues | type == "array" and length > 0 and all(.[]; issue))
       and (.snapshot | snapshot) and has("resolution")
       and (if $s == "WAITING_USER" then .resolution == null
            elif $s == "SUPERSEDED" then (.superseded_from | str) and (.superseded_reason | str) and (.resolution == null or (.resolution | resolution))
            elif $s == "ACCEPTED" then (.resolution | resolution) and .resolution.outcome == "ACCEPT_CURRENT"
            else (.resolution | resolution) and .resolution.outcome != "ACCEPT_CURRENT" end)
       and (if $s == "CONSUMED" then (.consumed | obj and (.attempt | num) and (.at | str)) else true end)) as $ok
    | if $ok then $s else error("invalid") end' \
    "$REVIEW_ESCALATION" 2>/dev/null || echo CORRUPT
}
review_escalation_field() { jq -r "$1" "$REVIEW_ESCALATION"; }
review_escalation_open() { case "$(review_escalation_step)" in WAITING_USER|RESOLVED|CONTRACT_CHANGE_PENDING|CORRUPT) return 0;; *) return 1;; esac; }
review_escalation_corrupt_detail() {
  printf '%s' "리뷰 결정 대기 기록($REVIEW_ESCALATION)을 읽을 수 없다(JSON 손상·버전 불일치·알 수 없는 next_step·필수 필드 누락) —대기 없음으로 보지 않고 모델 0회로 멈춘다. 이전 사본(reviews/review-escalations/)·원장($REVIEW_RESOLUTIONS)과 대조해 복구한 뒤 재실행. 자동 복구 없음"
}
review_feature_id() { jq -r '.feature // ""' "$WORK_DIR/feature.json" 2>/dev/null || true; }

_review_escalation_units_hash() {
  {
    _fingerprint_files "$UNITS_MANIFEST_LOCK"
    { find "$WORK_DIR/units" -mindepth 2 -maxdepth 2 -name done.json -type f 2>/dev/null || true; } | LC_ALL=C sort | while IFS= read -r f; do _fingerprint_files "$f"; done
  } | sha256_stdin
}
# 결정이 적용될 전제: 피처 범위 코드·index·합의 입력·리뷰 계약 문서·완료 unit 기록·리뷰 계약 버전.
review_escalation_snapshot_json() {
  local approval index docs design impl units
  approval="$(compute_approval_fingerprint)" || return 1
  index="$(compute_index_fingerprint)" || return 1
  docs="$(review_contract_docs_json approval)" || return 1
  design="$(consensus_pass_fingerprint design)" || return 1
  impl="$(consensus_pass_fingerprint impl)" || return 1
  units="$(_review_escalation_units_hash)" || return 1
  jq -nc --arg approval "$approval" --arg index "$index" --argjson docs "$docs" --arg design "$design" --arg impl "$impl" --arg units "$units" \
    --argjson rcv "$REVIEWER_CONTRACT_VERSION" --argjson ckv "$REVIEW_CHECKPOINT_VERSION" \
    '{source:{approval_fingerprint:$approval, index_fingerprint:$index}, units_hash:$units,
      contract:{design_pass_fingerprint:$design, impl_pass_fingerprint:$impl, review_docs:$docs},
      versions:{reviewer_contract:$rcv, review_checkpoint:$ckv}}'
}
# 대기 기록 이후 달라진 전제, 한 줄 하나(빈 출력 = 그대로). contract 인자면 계약 입력만 본다.
review_escalation_drift() { # [contract]
  local cur cur_tree review review_sha=""
  cur="$(review_escalation_snapshot_json)" || { echo "현재 지문 계산 실패(범위 manifest·git 상태 확인)"; return 0; }
  # 기록 당시 tree 는 연결 attempt 의 수정자 write-set 기준(prev_tree)이 된다 — 범위 밖 변경도 그 뒤 수정자 탓으로 잡히지 않게 전체 tree 를 대조한다
  cur_tree="$(snapshot_worktree_tree)" || { echo "작업 트리 스냅샷 실패"; return 0; }
  review="$(jq -r '.review // ""' "$REVIEW_ESCALATION")"
  [ ! -f "$review" ] || review_sha="$(sha256_stdin < "$review")"
  jq -r --argjson cur "$cur" --arg only "${1:-}" --arg tree "$(jq -r '.tree // ""' "$REVIEW_ESCALATION")" --arg cur_tree "$cur_tree" --arg review_sha "$review_sha" '
    .snapshot as $old
    | (if $only == "" then
        (if $review_sha != .review_sha256 then "원본 리뷰(\(.review) — 없거나 기록 당시와 내용이 다르다)" else empty end),
        (if $old.source.approval_fingerprint != $cur.source.approval_fingerprint then "피처 범위 코드·범위 manifest" else empty end),
        (if $tree != "" and $tree != $cur_tree then "작업 트리(범위 밖 포함 — 기록 당시 tree \($tree[0:12]))" else empty end),
        (if $old.source.index_fingerprint != $cur.source.index_fingerprint then "git index" else empty end),
        (if $old.units_hash != $cur.units_hash then "구현 단위 lock·완료 기록(units/*/done.json)" else empty end),
        (if $old.versions != $cur.versions then "리뷰어 계약·리뷰 체크포인트 버전" else empty end)
      else empty end),
      (if $old.contract.design_pass_fingerprint != $cur.contract.design_pass_fingerprint then "design 합의 입력(request·design·scope=design 결정·conventions)" else empty end),
      (if $old.contract.impl_pass_fingerprint != $cur.contract.impl_pass_fingerprint then "impl 합의 입력(implementation·approach·scope·units·사용자 결정·conventions)" else empty end),
      ($old.contract.review_docs as $a | $cur.contract.review_docs as $b
        | (($a + $b) | keys[]) as $k | select($a[$k] != $b[$k]) | "리뷰 계약 문서 " + $k)' "$REVIEW_ESCALATION"
}

# 같은 피처의 이전 에스컬레이션과 이어 본 이력(진단 — 판정·자동 병합·자동 기각에 쓰지 않는다):
#   ordinal(몇 번째), previous(이전 에스컬레이션과 그 결정), repeated(이번 issue 중 이전 issue 와 category·code_refs·basis_refs 가 같은 것과 그때의 결정),
#   첫 에스컬레이션 이후 모델 호출 수·보고 비용(usage.jsonl). 입력: 새 리뷰 파일. 이전 기록 = reviews/review-escalations/*.json + 지금의 대기 기록.
_review_escalation_history_json() { # review-file
  local files=() f ledger='[]' usage='[]'
  for f in "$WORK_DIR"/reviews/review-escalations/*.json "$REVIEW_ESCALATION"; do [ -f "$f" ] && files+=("$f"); done
  [ ! -f "$REVIEW_RESOLUTIONS" ] || ledger="$(jq -sc '.' "$REVIEW_RESOLUTIONS" 2>/dev/null || echo '[]')"
  [ ! -f "$WORK_DIR/usage.jsonl" ] || usage="$(jq -sc '[.[] | {recorded_at, cost_usd}]' "$WORK_DIR/usage.jsonl" 2>/dev/null || echo '[]')"
  { [ ${#files[@]} -eq 0 ] && echo '[]' || jq -sc '[.[] | select(type == "object" and (.escalation_id | type) == "string")] | unique_by(.escalation_id) | sort_by(.recorded_at)' "${files[@]}" 2>/dev/null || echo '[]'; } \
  | jq -c --slurpfile r "$1" --argjson ledger "$ledger" --argjson usage "$usage" '
      . as $prev
      | def key: {category, code_refs:((.code_refs // []) | sort), basis_refs:((.basis_refs // []) | sort)};
        def action_of($eid; $iid): ([$ledger[] | select(.escalation_id == $eid) | .resolutions[]? | select(.issue_id == $iid) | .action] | last) // null;
      ($prev | map({escalation_id, reason, attempt, round, recorded_at, next_step, outcome:(.resolution.outcome // null)})) as $p
      | ([$r[0].issues[] as $i
          | [$prev[] as $e | $e.issues[] | select(key == ($i | key)) | {previous_escalation:$e.escalation_id, previous_issue_id:.id, previous_action:action_of($e.escalation_id; .id)}] as $hits
          | (([$hits[] | select(.previous_issue_id == $i.id)] | last) // ($hits | last)) as $hit
          | select($hit != null) | {id:$i.id} + $hit]) as $rep
      | (if ($p | length) > 0 then ($p[0].recorded_at) else null end) as $since
      | ([$usage[] | select($since != null and (.recorded_at // "") >= $since)]) as $u
      | {ordinal:(($p | length) + 1), previous:$p, repeated:$rep,
         since_first:(if $since == null then null else {at:$since, model_calls:($u | length),
           reported_cost_usd:([$u[] | .cost_usd // empty] | add // 0), unobserved_cost_calls:([$u[] | select(.cost_usd == null)] | length)} end)}'
}

# 리뷰 루프가 DEADLOCK/MAX_ROUNDS 로 사용자에게 돌아가기 직전(체크포인트 초기화 전)에 남긴다. 이전 기록은 reviews/review-escalations/ 에 보존한다.
review_escalation_record() { # reason review attempt round tree
  local snapshot id prev history
  snapshot="$(review_escalation_snapshot_json)" || return 1
  history="$(_review_escalation_history_json "$2")" || history=null
  [ -n "$history" ] || history=null
  id="rev-esc-a$(printf '%02d' "$3")-r$(printf '%02d' "$4")-$(uuidgen | tr 'A-Z' 'a-z' | cut -c1-8)"
  if [ -f "$REVIEW_ESCALATION" ]; then
    prev="$(jq -r '.escalation_id // "unknown"' "$REVIEW_ESCALATION" 2>/dev/null)" || prev=unknown
    mkdir -p "$WORK_DIR/reviews/review-escalations" && cp "$REVIEW_ESCALATION" "$WORK_DIR/reviews/review-escalations/$prev.json" || return 1
  fi
  jq -n --argjson v "$REVIEW_ESCALATION_VERSION" --arg id "$id" --arg feature "$(review_feature_id)" --arg reason "$1" --arg review "$2" \
    --arg sha "$(sha256_stdin < "$2")" --argjson attempt "$3" --argjson round "$4" --arg tree "$5" --argjson snapshot "$snapshot" \
    --slurpfile r "$2" --argjson actions "$REVIEW_RESOLUTION_ACTIONS" --argjson history "$history" --arg now "$(date '+%FT%T%z')" \
    '{version:$v, escalation_id:$id, feature_id:$feature, reason:$reason, attempt:$attempt, round:$round, review:$review, review_sha256:$sha, tree:$tree,
      issues:[$r[0].issues[] | {id, action, category, code_refs, basis_refs, why_blocks_now, required_outcome, allowed_actions:$actions}],
      snapshot:$snapshot, history:$history, next_step:"WAITING_USER", resolution:null, recorded_at:$now, updated_at:$now}' > "$REVIEW_ESCALATION.tmp" \
    && mv "$REVIEW_ESCALATION.tmp" "$REVIEW_ESCALATION" || return 1
  review_resolution_template > "$REVIEW_RESOLUTION_TEMPLATE"
}
review_resolution_template() {
  jq --argjson v "$REVIEW_RESOLUTION_INPUT_VERSION" '{version:$v, feature_id, escalation_id, attempt, round, review_sha256,
      resolutions:[.issues[] | {issue_id:.id, action:$hint}]}' --arg hint "$REVIEW_RESOLUTION_ACTION_HINT" "$REVIEW_ESCALATION"
}
review_escalation_set() { # jq-filter [jq args...] — updated_at 갱신 포함
  local filter="$1"; shift
  jq "$@" --arg now_ "$(date '+%FT%T%z')" "$filter | .updated_at=\$now_" "$REVIEW_ESCALATION" > "$REVIEW_ESCALATION.tmp" && mv "$REVIEW_ESCALATION.tmp" "$REVIEW_ESCALATION"
}
review_escalation_supersede() { # why
  review_escalation_set '.superseded_from=.next_step | .next_step="SUPERSEDED" | .superseded_reason=$why' --arg why "$1"
}

review_resolution_ledger_entry() { # escalation_id → 원장 줄(없으면 빈 출력)
  [ -f "$REVIEW_RESOLUTIONS" ] || return 0
  jq -c --arg id "$1" 'select(.escalation_id==$id)' "$REVIEW_RESOLUTIONS" | tail -1
}
_review_resolution_identity() { jq -Sc '{escalation_id, review_sha256, resolutions}' | sha256_stdin; } # stdin: 원장 줄 또는 정규화한 입력

# 사용자 답(오케스트레이터가 사용자에게 확인받아 쓴 JSON)을 검증해 원장에 수용한다. 모델 호출 없음.
#   0: REVIEW_RESOLUTION_OUTCOME = FIX | DISPUTE | CONTRACT_CHANGE | STOP(아무것도 쓰지 않음) | DUPLICATE(이미 수용한 같은 답 — 재소비 없음)
#   1: REVIEW_RESOLUTION_ERRORS(한 줄 하나) — 원장·대기 기록·체크포인트 불변
REVIEW_RESOLUTION_OUTCOME=""; REVIEW_RESOLUTION_ERRORS=""
review_resolution_accept() { # input-file
  local in="$1" step errs normalized rsha drift outcome entry seq review next_step
  REVIEW_RESOLUTION_OUTCOME=""; REVIEW_RESOLUTION_ERRORS=""
  step="$(review_escalation_step)"
  case "$step" in
    WAITING_USER|RESOLVED|CONTRACT_CHANGE_PENDING|CONSUMED|ACCEPTED) ;;
    *) REVIEW_RESOLUTION_ERRORS="대기 중인 구현 리뷰 에스컬레이션이 없다($REVIEW_ESCALATION${step:+, 상태 $step}) — 리뷰 결정은 러너가 발급한 대기 기록에만 답할 수 있다"; return 1;;
  esac
  [ -f "$in" ] || { REVIEW_RESOLUTION_ERRORS="입력 파일 없음: $in"; return 1; }
  jq -e 'type=="object"' "$in" >/dev/null 2>&1 || { REVIEW_RESOLUTION_ERRORS="입력이 JSON 객체가 아니다: $in"; return 1; }
  errs="$(jq -r --slurpfile p "$REVIEW_ESCALATION" --argjson v "$REVIEW_RESOLUTION_INPUT_VERSION" --argjson actions "$REVIEW_RESOLUTION_ACTIONS" --arg hint "$REVIEW_RESOLUTION_ACTION_HINT" '
    $p[0] as $p | [$p.issues[].id] as $ids
    | (keys - ["version","feature_id","escalation_id","attempt","round","review_sha256","resolutions"]) as $extra
    | (if ($extra|length) > 0 then "정의되지 않은 필드: \($extra|join(","))" else empty end),
      (if .version != $v then "version 은 \($v) 이어야 한다(입력 \(.version|tostring))" else empty end),
      (if .feature_id != $p.feature_id then "feature_id 가 대기 기록(\($p.feature_id|tostring))과 다르다(입력 \(.feature_id|tostring)) — 다른 피처의 답" else empty end),
      (if .escalation_id != $p.escalation_id then "escalation_id 가 대기 기록(\($p.escalation_id))과 다르다(입력 \(.escalation_id|tostring)) — 이전·다른 에스컬레이션의 답" else empty end),
      (if .attempt != $p.attempt or .round != $p.round then "attempt/round 가 대기 기록(\($p.attempt)/\($p.round))과 다르다(입력 \(.attempt|tostring)/\(.round|tostring))" else empty end),
      (if .review_sha256 != $p.review_sha256 then "review_sha256 이 대기 리뷰의 내용 해시와 다르다" else empty end),
      (if (.resolutions|type) != "array" then "resolutions 는 배열이어야 한다"
       else
         (.resolutions[] | if type != "object" then "resolutions 의 원소는 객체여야 한다" else
             ((keys - ["issue_id","action","evidence","note"]) as $x | if ($x|length) > 0 then "\(.issue_id|tostring): 정의되지 않은 필드 \($x|join(","))" else empty end),
             (.issue_id as $i | if ($i|type) != "string" then "issue_id 는 문자열이어야 한다" elif ($ids | index([$i])) == null then "\($i): 대기 리뷰에 없는 issue" else empty end),
             (.action as $a | if ($actions | index([$a])) == null then "\(.issue_id|tostring): action 은 \($hint) 중 하나(입력 \(.action|tostring))" else empty end),
             (if .action == "DISPUTE" and (((.evidence|type) != "string") or ((.evidence // "") | gsub("\\s"; "")) == "") then "\(.issue_id|tostring): DISPUTE 는 evidence(근거가 되는 현재 계약·코드 위치와 이유) 필수" else empty end),
             (if .action != "DISPUTE" and has("evidence") then "\(.issue_id|tostring): evidence 는 DISPUTE 에만 쓴다" else empty end),
             (if has("note") and (.note|type) != "string" then "\(.issue_id|tostring): note 는 문자열이어야 한다" else empty end)
           end),
         ([.resolutions[] | objects | .issue_id] | group_by(.) | map(select(length > 1)) | .[] | "\(.[0]|tostring): 같은 issue 에 답이 둘 이상(중복·상충)"),
         (($ids - [.resolutions[] | objects | .issue_id]) | if length > 0 then "답 없는 issue: \(join(",")) — 모든 issue 에 답해야 한다(보류는 STOP)" else empty end),
         (if any(.resolutions[] | objects; .action == "ACCEPT_CURRENT") and any(.resolutions[] | objects; .action != "ACCEPT_CURRENT")
          then "ACCEPT_CURRENT 는 모든 issue 에 함께 답한다 — 지금 코드를 리뷰 승인 없이 수용하는 결정은 남은 issue 전체의 위험을 받아들이는 것이다(일부만 수용하려면 나머지를 FIX/DISPUTE 로 먼저 해결)" else empty end)
       end)' "$in" 2>&1)" || errs="입력 해석 실패: $errs"
  [ -z "$errs" ] || { REVIEW_RESOLUTION_ERRORS="$errs"; return 1; }
  review="$(review_escalation_field '.review')"
  { [ -f "$review" ] && [ "$(sha256_stdin < "$review")" = "$(review_escalation_field '.review_sha256')" ]; } \
    || { REVIEW_RESOLUTION_ERRORS="대기 기록이 가리키는 원본 리뷰($review)가 없거나 기록 당시와 내용이 다르다 — 결정을 적용할 근거가 없다"; return 1; }
  normalized="$(jq -Sc '{escalation_id, review_sha256, resolutions:(.resolutions | map({issue_id, action, evidence:(.evidence // ""), note:(.note // "")}) | sort_by(.issue_id))}' "$in")" || return 1
  rsha="$(printf '%s' "$normalized" | _review_resolution_identity)"
  if [ "$step" != WAITING_USER ]; then
    [ "$(review_escalation_field '.resolution.resolution_sha256 // ""')" = "$rsha" ] || { REVIEW_RESOLUTION_ERRORS="이 에스컬레이션은 이미 다른 답으로 수용됐다(상태 $step) — 결정 한 번은 한 번만 소비된다. 새 결정은 다음 에스컬레이션에서만"; return 1; }
    REVIEW_RESOLUTION_OUTCOME=DUPLICATE; return 0
  fi
  if jq -e 'any(.resolutions[]; .action=="STOP")' "$in" >/dev/null; then REVIEW_RESOLUTION_OUTCOME=STOP; return 0; fi
  if jq -e 'all(.resolutions[]; .action=="ACCEPT_CURRENT")' "$in" >/dev/null; then outcome=ACCEPT_CURRENT
  elif jq -e 'any(.resolutions[]; .action=="CONTRACT_CHANGE")' "$in" >/dev/null; then outcome=CONTRACT_CHANGE
  elif jq -e 'any(.resolutions[]; .action=="FIX")' "$in" >/dev/null; then outcome=FIX
  else outcome=DISPUTE; fi
  if [ "$outcome" != CONTRACT_CHANGE ]; then
    drift="$(review_escalation_drift)"
    [ -z "$drift" ] || { REVIEW_RESOLUTION_ERRORS="에스컬레이션 이후 결정의 전제가 바뀌었다: $(printf '%s' "$drift" | paste -sd, -) — 과거 리뷰 결정은 다른 소스·계약에 적용하지 않는다"; return 1; }
  fi
  entry="$(review_resolution_ledger_entry "$(review_escalation_field '.escalation_id')")"
  if [ -n "$entry" ]; then
    # 원장 기록 뒤 대기 기록 갱신 전에 멈춘 실행의 재제출 — 같은 답이면 원장 줄을 다시 쓰지 않는다
    [ "$(jq -r '.resolution_sha256' <<< "$entry")" = "$rsha" ] || { REVIEW_RESOLUTION_ERRORS="원장에 이 에스컬레이션의 다른 답이 이미 있다 — 원장과 대기 기록이 어긋났다(수동 확인 필요)"; return 1; }
    seq="$(jq -r '.seq' <<< "$entry")"
  else
    seq=$(( $( { [ -f "$REVIEW_RESOLUTIONS" ] && wc -l < "$REVIEW_RESOLUTIONS"; } || echo 0) + 1 ))
    jq -nc --argjson n "$normalized" --argjson seq "$seq" --arg rsha "$rsha" --arg outcome "$outcome" --arg in "$in" --slurpfile p "$REVIEW_ESCALATION" --arg now "$(date '+%FT%T%z')" \
      '$p[0] as $p | {version:1, seq:$seq, escalation_id:$n.escalation_id, feature_id:$p.feature_id, attempt:$p.attempt, round:$p.round, reason:$p.reason,
        review:$p.review, review_sha256:$n.review_sha256, resolution_sha256:$rsha, outcome:$outcome, resolutions:$n.resolutions, input:$in, accepted_at:$now}' \
      >> "$REVIEW_RESOLUTIONS" || return 1
  fi
  if [ "$outcome" = CONTRACT_CHANGE ]; then next_step=CONTRACT_CHANGE_PENDING
  elif [ "$outcome" = ACCEPT_CURRENT ]; then next_step=ACCEPTED
  else next_step=RESOLVED; fi
  review_escalation_set '.next_step=$step | .resolution={seq:$seq, resolution_sha256:$rsha, outcome:$outcome,
      fix_ids:[$n.resolutions[] | select(.action=="FIX") | .issue_id], dispute_ids:[$n.resolutions[] | select(.action=="DISPUTE") | .issue_id],
      contract_change_ids:[$n.resolutions[] | select(.action=="CONTRACT_CHANGE") | .issue_id],
      accept_ids:[$n.resolutions[] | select(.action=="ACCEPT_CURRENT") | .issue_id], accepted_at:$now_}' \
    --arg step "$next_step" --argjson seq "$seq" --arg rsha "$rsha" --arg outcome "$outcome" --argjson n "$normalized" \
    || return 1
  REVIEW_RESOLUTION_OUTCOME="$outcome"
}

# 새 attempt 디렉터리의 연결 기록이 원장의 수용된 결정과 맞으면 그 결정의 식별 해시를 낸다. 1 = 연결 없음, 2 = 불일치(사유 출력).
review_resolution_link_identity() { # attempt-dir
  local link="$1/$REVIEW_RESOLUTION_LINK" id sha entry fixer source
  [ -f "$link" ] || return 1
  id="$(jq -r '.escalation_id // ""' "$link" 2>/dev/null)"; sha="$(jq -r '.resolution_sha256 // ""' "$link" 2>/dev/null)"
  entry="$(review_resolution_ledger_entry "$id")"
  [ -n "$entry" ] || { echo "연결 기록($link)의 결정 ${id:-?} 이 원장에 없다"; return 2; }
  { [ "$(jq -r '.resolution_sha256' <<< "$entry")" = "$sha" ] && [ "$(_review_resolution_identity <<< "$entry")" = "$sha" ]; } \
    || { echo "연결 기록·원장의 결정 내용 해시가 맞지 않다($id)"; return 2; }
  source="$(jq -r '.source_review // ""' "$link")"
  { [ -f "$source" ] && [ "$(sha256_stdin < "$source")" = "$(jq -r '.review_sha256' <<< "$entry")" ] \
      && [ "$(jq -r '.source_review_sha256 // ""' "$link")" = "$(jq -r '.review_sha256' <<< "$entry")" ]; } \
    || { echo "원본 리뷰(${source:-?})가 결정 수용 당시와 다르다($id)"; return 2; }
  fixer="$(jq -r '.fixer_review // ""' "$link")"
  [ -z "$fixer" ] || [ "$(sha256_stdin < "$fixer" 2>/dev/null)" = "$(jq -r '.fixer_review_sha256' "$link")" ] \
    || { echo "수정자 입력($fixer)이 연결 당시와 다르다"; return 2; }
  printf '%s' "$sha"
}
# 결정 이력 승계 기록 자체(형식·출처)와 원장의 수용된 결정이 맞으면 **승계 기록 전체**의 해시를 낸다 — 기록의 어느 필드가 바뀌어도
# 그 attempt 의 리뷰 입력·승인 지문이 달라진다. 1 = 승계 없음, 2 = 불일치(사유 출력).
review_resolution_carry_identity() { # attempt-dir
  local carry="$1/$REVIEW_RESOLUTION_CARRY" id sha entry from
  [ -f "$carry" ] || return 1
  jq -se 'length == 1 and (.[0] | type == "object"
      and (keys == ["carried_at","carried_from","contract_changed","escalation_id","resolution_sha256","version"])
      and .version == 1 and (.escalation_id | type == "string" and length > 0) and (.resolution_sha256 | type == "string" and length > 0)
      and (.carried_from | type == "string" and length > 0) and (.contract_changed | type == "string") and (.carried_at | type == "string" and length > 0))' \
    "$carry" >/dev/null 2>&1 || { echo "결정 이력 승계 기록($carry)의 형식이 맞지 않다(version·필드·타입)"; return 2; }
  id="$(jq -r '.escalation_id' "$carry")"; sha="$(jq -r '.resolution_sha256' "$carry")"; from="$(jq -r '.carried_from' "$carry")"
  entry="$(review_resolution_ledger_entry "$id")"
  [ -n "$entry" ] || { echo "결정 이력 승계 기록($carry)의 결정 $id 이 원장에 없다"; return 2; }
  { [ "$(jq -r '.resolution_sha256' <<< "$entry")" = "$sha" ] && [ "$(_review_resolution_identity <<< "$entry")" = "$sha" ]; } \
    || { echo "결정 이력 승계 기록·원장의 결정 내용 해시가 맞지 않다($id)"; return 2; }
  # 출처: 이 attempt 보다 앞선 attempt 의 연결 기록 또는 승계 기록이고, 같은 결정을 가리켜야 한다
  case "$from" in
    "$WORK_DIR"/reviews/impl-attempt-[0-9][0-9]/"$REVIEW_RESOLUTION_LINK"|"$WORK_DIR"/reviews/impl-attempt-[0-9][0-9]/"$REVIEW_RESOLUTION_CARRY") ;;
    *) echo "결정 이력 승계 기록의 출처($from)가 이전 attempt 의 연결·승계 기록이 아니다"; return 2;;
  esac
  { [ "$((10#$(basename "$(dirname "$from")" | sed 's/^impl-attempt-//')))" -lt "$((10#$(basename "$1" | sed 's/^impl-attempt-//')))" ] \
      && [ "$(jq -r '.escalation_id // ""' "$from" 2>/dev/null)" = "$id" ]; } \
    || { echo "결정 이력 승계 기록의 출처($from)가 없거나 앞선 attempt 가 아니거나 다른 결정을 가리킨다"; return 2; }
  jq -Sc . "$carry" | sha256_stdin
}
# 코드 변경(빠른 검사 위반 수정·review-gap 워커·사람의 수정)으로 새 attempt 가 열릴 때, 직전 attempt 가 이어받은 사용자 결정(연결 또는 승계)을
# 참고 이력으로 잇는다 — 그 결정이 직전 attempt 에 소비된 채(CONSUMED)일 때. 결정 이후 계약 입력이 바뀌었으면 이력이 현재 계약과 맞는지
# 기계적으로 알 수 없으므로 바뀐 항목을 기록에 남기고, 리뷰어 입력에 근거를 현재 계약으로 다시 확인하라는 경고를 붙인다(이력은 어느 경우에도 자동 적용되지 않는다).
# 합의·unit 계약 지문에는 들어가지 않는다(리뷰 attempt 디렉터리의 기록일 뿐이다).
# 직전 attempt 는 이 attempt 보다 앞선 attempt 중 완성된 파일(.tmp 제외)이 하나라도 있는 가장 가까운 것이다 — 디렉터리만 만들었거나 저장 도중 멈춘 attempt 를 건너뛴다.
#   0: 승계 기록을 썼다(REVIEW_RESOLUTION_CARRY_DRIFT = 결정 이후 바뀐 계약 입력, 없으면 빈 값) / 1: 이을 결정이 없다 / 2: 기록 저장 실패
REVIEW_RESOLUTION_CARRY_DRIFT=""
review_resolution_carry_into() { # new-attempt-dir
  local id src="" f n prev=""
  REVIEW_RESOLUTION_CARRY_DRIFT=""
  [ "$(review_escalation_step)" = CONSUMED ] || return 1
  id="$(review_escalation_field '.escalation_id')"
  n="$((10#$(basename "$1" | sed 's/^impl-attempt-//') - 1))"
  while [ "$n" -ge 1 ]; do
    f="$WORK_DIR/reviews/impl-attempt-$(printf '%02d' "$n")"
    if [ -d "$f" ] && [ -n "$(find "$f" -type f ! -name '*.tmp' 2>/dev/null | head -1)" ]; then prev="$f"; break; fi
    n=$((n - 1))
  done
  [ -n "$prev" ] || return 1
  for f in "$prev/$REVIEW_RESOLUTION_LINK" "$prev/$REVIEW_RESOLUTION_CARRY"; do
    if [ "$(jq -r '.escalation_id // ""' "$f" 2>/dev/null)" = "$id" ]; then src="$f"; break; fi
  done
  [ -n "$src" ] || return 1
  REVIEW_RESOLUTION_CARRY_DRIFT="$(review_escalation_drift contract | paste -sd, -)"
  { jq -n --arg id "$id" --arg sha "$(review_escalation_field '.resolution.resolution_sha256')" --arg from "$src" --arg drift "$REVIEW_RESOLUTION_CARRY_DRIFT" --arg now "$(date '+%FT%T%z')" \
      '{version:1, escalation_id:$id, resolution_sha256:$sha, carried_from:$from, contract_changed:$drift, carried_at:$now}' > "$1/$REVIEW_RESOLUTION_CARRY.tmp" \
    && mv "$1/$REVIEW_RESOLUTION_CARRY.tmp" "$1/$REVIEW_RESOLUTION_CARRY"; } 2>/dev/null || { rm -f "$1/$REVIEW_RESOLUTION_CARRY.tmp"; return 2; }
}
# 리뷰 입력 지문(인자 하나)·승인 체크포인트(approval)의 계약 문서 지문. 결정에 연결되거나 결정 이력을 승계한 attempt 만 그 결정의 식별 해시를 더한다
# (둘 다 없는 attempt 는 종전과 같은 바이트).
review_attempt_docs_json() { # attempt-dir [approval]
  local docs link carry rc=0 crc=0
  docs="$(review_contract_docs_json "${2:-}")" || return 1
  link="$(review_resolution_link_identity "$1")" || rc=$?
  case "$rc" in
    0) docs="$(jq -Sc --arg s "$link" '. + {"review-resolution":$s}' <<< "$docs")";;
    1) ;;
    *) docs="$(jq -Sc '. + {"review-resolution":"INVALID"}' <<< "$docs")";;
  esac
  carry="$(review_resolution_carry_identity "$1")" || crc=$?
  case "$crc" in
    0) jq -Sc --arg s "$carry" '. + {"review-resolution-carry":$s}' <<< "$docs";;
    1) printf '%s' "$docs";;
    *) jq -Sc '. + {"review-resolution-carry":"INVALID"}' <<< "$docs";;
  esac
}
# 결정 이력을 승계한 attempt 의 리뷰어 입력에 붙는 참고 블록(PREV_CONTEXT 뒤). 이력은 판정 근거가 아니다 — 리뷰어는 바뀐 코드·현재 계약으로 독립 판정한다.
review_resolution_carry_context() { # attempt-dir
  local carry="$1/$REVIEW_RESOLUTION_CARRY" entry
  entry="$(review_resolution_ledger_entry "$(jq -r '.escalation_id' "$carry")")"
  jq -nr --argjson e "$entry" --arg ledger "$REVIEW_RESOLUTIONS" --arg drift_record "$(jq -r '.contract_changed // ""' "$carry")" '
    ($drift_record | gsub("design 합의 입력\\([^)]*\\)"; "design agreement inputs") | gsub("impl 합의 입력\\([^)]*\\)"; "impl agreement inputs")
      | gsub("리뷰 계약 문서 "; "review contract document ")) as $drift
    | ([$e.resolutions[] | select(.action=="FIX") | .issue_id] | join(", ")) as $fix
    | ([$e.resolutions[] | select(.action=="DISPUTE") | "\(.issue_id): \(.evidence)"] | join(" / ")) as $dispute
    | ([$e.resolutions[] | select(.note != "") | "\(.issue_id): \(.note)"] | join(" / ")) as $notes
    | "[USER REVIEW DECISION HISTORY — reference] This attempt started anew after a previous attempt, which continued from a user review decision (\($e.escalation_id), ledger \($ledger) — after \($e.reason) of the attempt \($e.attempt) round \($e.round) review), ended with code changes. What follows is reference history only, not a judgment basis — judge independently from the current code · contract · diff, and do not follow history that does not match the current contract."
      + (if $drift != "" then " [CAUTION] Contract inputs changed after this decision (\($drift)) — the history is only preserved as a record, and the validity of the decisions is a separate matter. Re-examine the basis of each decision against the current contract, and do not apply past decisions that conflict with the current contract." else "" end)
      + (if $fix != "" then " FIX history: \($fix) — the user accepted the findings and the fixer of the previous attempt applied them. Judge again whether the current code satisfies that required_outcome." else "" end)
      + (if $dispute != "" then " DISPUTE history (user objections and evidence): \($dispute) — not a contract decision. Check the evidence against the current code · contract; if it still holds, do not raise the same finding again; if it does not, raise the finding with its evidence location." else "" end)
      + (if $notes != "" then " User notes (non-normative reference — they do not change REQUIRED or material contracts): \($notes)" else "" end)'
}
# 연결된 attempt 의 리뷰어 입력에 붙는 출처 블록(PREV_CONTEXT 뒤).
# 결정 직후의 첫 리뷰(round 2)에만 "원본 리뷰가 직전 리뷰"·"수정자는 DISPUTE 를 고치지 않았다" 를 싣는다 — 그 뒤 라운드는 출처와 DISPUTE 근거만.
review_resolution_context() { # attempt-dir round
  local link="$1/$REVIEW_RESOLUTION_LINK" entry
  entry="$(review_resolution_ledger_entry "$(jq -r '.escalation_id' "$link")")"
  jq -r --argjson e "$entry" --arg ledger "$REVIEW_RESOLUTIONS" --argjson first "$([ "${2:-2}" = 2 ] && echo true || echo false)" '
    ([$e.resolutions[] | select(.action=="FIX") | .issue_id] | join(", ")) as $fix
    | ([$e.resolutions[] | select(.action=="DISPUTE") | "\(.issue_id): \(.evidence)"] | join(" / ")) as $dispute
    | ([$e.resolutions[] | select(.note != "") | "\(.issue_id): \(.note)"] | join(" / ")) as $notes
    | "[USER REVIEW DECISION — source of this attempt] This attempt continues from the review decision (\($e.escalation_id), ledger \($ledger)) the user made after the attempt \($e.attempt) round \($e.round) review (\(.source_review)) stopped with \($e.reason)."
      + (if $first then " That review is the previous review for this round." else "" end)
      + (if $fix != "" and $first then " FIX-confirmed issues: \($fix) — the user accepted the findings and the fixer fixed them within the current contract. Even if the fixer left an issue as REJECT or DEFER, do not drop the issue because of that record alone; keep it as UNRESOLVED_PREVIOUS if the result does not satisfy required_outcome." else "" end)
      + (if $dispute != "" then " DISPUTE issues (user objections and evidence): \($dispute) — only an objection; it is neither a fixer REJECT nor a confirmed user decision in the ledger, and it does not change the contract. Re-judge independently from the current contract · code · diff the evidence points at, and keep it as UNRESOLVED_PREVIOUS if the finding is still a contract violation." + (if $first then " The fixer did not fix these issues." else "" end) else "" end)
      + (if $notes != "" then " User notes (non-normative reference — they do not change REQUIRED or material contracts): \($notes)" else "" end)' "$link"
}

# 편집 역할(디자이너·수정자·워커)은 리뷰 결정 기록을 쓸 권한이 없다. 호출 전후 해시가 다르면 결과를 받지 않고 가드를 남긴다(되돌리기 전에는 재개 거부).
review_resolution_state_hash() {
  {
    _fingerprint_files "$REVIEW_ESCALATION" "$REVIEW_RESOLUTIONS"
    { find "$WORK_DIR/reviews" -mindepth 2 -maxdepth 2 -type f \( -name "$REVIEW_RESOLUTION_LINK" -o -name "$REVIEW_RESOLUTION_FIXER_INPUT" -o -name "$REVIEW_RESOLUTION_CARRY" \) 2>/dev/null || true; } \
      | LC_ALL=C sort | while IFS= read -r f; do _fingerprint_files "$f"; done
  } | sha256_stdin
}
# 여기서는 가드를 기록만 한다 — 호출자가 기존 사후 게이트(기준선 기록·index·manifest·write-set)를 먼저 지난 뒤 review_resolution_stop_if_tampered 로 멈춘다.
review_resolution_edit_check() { # before actor
  local after
  after="$(review_resolution_state_hash)"
  [ "$after" != "$1" ] || return 0
  jq -n --arg e "$1" --arg o "$after" --arg a "$2" --arg now "$(date '+%FT%T%z')" '{active:true, expected:$e, observed:$o, actor:$a, recorded_at:$now}' \
    > "$REVIEW_RESOLUTION_GUARD.tmp" && mv "$REVIEW_RESOLUTION_GUARD.tmp" "$REVIEW_RESOLUTION_GUARD"
}
review_resolution_guard_active() { [ -f "$REVIEW_RESOLUTION_GUARD" ] && jq -e '.active == true' "$REVIEW_RESOLUTION_GUARD" >/dev/null 2>&1; }
review_resolution_stop_if_tampered() { # where
  review_resolution_guard_active || return 0
  echo "[STOP] REVIEW_RESOLUTION_TAMPERED: $(jq -r '.actor' "$REVIEW_RESOLUTION_GUARD") 호출 중 리뷰 결정 기록($REVIEW_ESCALATION · $REVIEW_RESOLUTIONS · reviews/impl-attempt-*/review-resolution-*.json)이 바뀌었다($1) — 편집 역할은 사용자 결정 기록을 쓸 수 없다. 세션·결과를 수용하지 않고 멈춘다. 코드 변경은 보존한다(자동 복구 없음)" >&2
  exit 1
}
require_review_resolution_guard_resolved() {
  review_resolution_guard_active || return 0
  if [ "$(review_resolution_state_hash)" != "$(jq -r '.expected' "$REVIEW_RESOLUTION_GUARD")" ]; then
    echo "[STOP] 리뷰 결정 기록이 편집 역할($(jq -r '.actor' "$REVIEW_RESOLUTION_GUARD")) 호출 전 상태로 복구되지 않았다 — 자동 복구 없음" >&2
    return 1
  fi
  jq '.active = false' "$REVIEW_RESOLUTION_GUARD" > "$REVIEW_RESOLUTION_GUARD.tmp" && mv "$REVIEW_RESOLUTION_GUARD.tmp" "$REVIEW_RESOLUTION_GUARD"
}

# 사용자 보고: 이슈와 입력 형식. 러너 detail·리뷰 루프 [STOP] 이 같은 문장을 쓴다.
review_escalation_history_line() { # 이력이 있으면 " [이력] …" 한 덩어리(없으면 무출력)
  jq -r 'select((.history // null) != null and .history.ordinal > 1) | .history as $h
    | " [이력] 이 피처의 \($h.ordinal)번째 구현 리뷰 에스컬레이션 — 이전: \([$h.previous[] | "\(.escalation_id)(\(.outcome // .next_step))"] | join(", "))."
      + (if ($h.repeated | length) > 0 then " 결정 뒤에도 같은 지적(category·코드 위치·근거 계약 동일)이 다시 막았다: \([$h.repeated[] | "\(.id) ← \(.previous_escalation) 의 \(.previous_issue_id)(그때 \(.previous_action // "결정 없음"))"] | join("; ")) — 같은 답을 되풀이하기 전에 지적의 근거와 계약을 다시 본다(요구 자체가 문제면 CONTRACT_CHANGE, 위험을 받아들이면 ACCEPT_CURRENT, 지적이 틀렸으면 DISPUTE+evidence). 유사 판정은 진단일 뿐 자동으로 합치거나 기각하지 않는다." else "" end)
      + (if $h.since_first != null then " 첫 에스컬레이션(\($h.since_first.at)) 이후 모델 호출 \($h.since_first.model_calls)회, 보고 비용 $\($h.since_first.reported_cost_usd)\(if $h.since_first.unobserved_cost_calls > 0 then ", 비용 미관측 \($h.since_first.unobserved_cost_calls)회" else "" end)." else "" end)' \
    "$REVIEW_ESCALATION" 2>/dev/null || true
}
review_escalation_detail() {
  local drift
  drift="$(review_escalation_drift | paste -sd, -)"
  printf '%s' "구현 리뷰가 $(review_escalation_field '.reason')(attempt $(review_escalation_field '.attempt') round $(review_escalation_field '.round'))로 멈췄다 — 에스컬레이션 $(review_escalation_field '.escalation_id'). 계약 결정이 아니므로 원장(decisions.jsonl)에 쓰지 않는다. 사용자가 issue 마다 고른 처리를 $REVIEW_RESOLUTION_TEMPLATE 사본에 적어(action: FIX = 현재 계약대로 고친다 / DISPUTE = 지적이 틀렸다는 이의, evidence 필수 — 리뷰어가 독립 재판정 / CONTRACT_CHANGE = 요구·계약을 실제로 바꾼다 — 사용자 결정(scope design|impl USER_DECISION)을 원장에 붙이고 그 결정을 반영한 계약 초안(--contract-draft)을 수용하는 기존 재합의 경로 / STOP = 보류 / ACCEPT_CURRENT = 리뷰 승인 없이 지금 코드를 수용하고 피처를 끝낸다 — 모든 issue 에 함께, 러너가 모델 없이 최종 검사(TEST_CMD·LINT_CMD·위험도 검증)를 돌려 통과하면 USER_ACCEPTED_UNAPPROVED(DONE 아님), 원본 반영은 별도 --apply-unapproved. 선택적 note 는 비규범 메모) 'feature-run.sh$( [ -z "$(review_feature_id)" ] || printf ' --feature %s' "$(review_feature_id)") --review-resolution <그 파일>' 로 넘긴다. 러너가 검증해 FIX 는 수정자 → 새 리뷰, DISPUTE 만이면 새 리뷰로 잇고 검증자·디자이너·완료 unit 워커는 부르지 않는다. 답 없이 재실행하면 모델 0회로 다시 멈춘다. 결정 없이 처음부터 새 리뷰를 원하면 --new-review-attempt. 이슈: $(jq -r '[.issues[] | "[\(.id)] \(.category) — \(.required_outcome) (코드: \(.code_refs | join(", ")))"] | join(" ; ")' "$REVIEW_ESCALATION")$(review_escalation_history_line)${drift:+ [주의] 에스컬레이션 이후 바뀐 전제: $drift — 이 상태로는 FIX/DISPUTE 를 수용하지 않는다. 의도한 계약 변경이면 CONTRACT_CHANGE 로 답하고(기존 재합의·영향 확정 경로), 아니면 바뀐 것을 되돌린다(원장은 append-only 라 추가한 USER_DECISION 은 CONTRACT_CHANGE 로만 처리한다)}"
}

# ---------- 사용자 수용(ACCEPT_CURRENT) — 리뷰 승인과 다른 사실이다 ----------
# user-acceptance.json 은 러너가 ACCEPTED 대기 기록에 대해 모델 없이 최종 검사를 통과시킨 뒤에만 쓴다. approved.fingerprint·리뷰 체크포인트는 쓰지 않는다.
# 지금도 유효한가: 대기 기록(ACCEPTED)·원장 줄(ACCEPT_CURRENT)·수용 기록의 결정 해시가 같고, 검사가 PASS 였고, 작업 트리·계약 입력이 그때 그대로다.
# 0 유효 / 1 무효(사유 한 줄 출력)
user_acceptance_current() {
  local entry tree drift
  [ -f "$USER_ACCEPTANCE" ] || { echo "수용 기록 없음($USER_ACCEPTANCE)"; return 1; }
  [ "$(review_escalation_step)" = ACCEPTED ] || { echo "리뷰 결정 대기 기록이 ACCEPTED 가 아님($(review_escalation_step))"; return 1; }
  entry="$(review_resolution_ledger_entry "$(review_escalation_field '.escalation_id')")"
  [ -n "$entry" ] && [ "$(jq -r '.outcome' <<< "$entry")" = ACCEPT_CURRENT ] || { echo "원장($REVIEW_RESOLUTIONS)에 이 에스컬레이션의 ACCEPT_CURRENT 줄이 없음"; return 1; }
  jq -e --argjson v "$USER_ACCEPTANCE_VERSION" --arg id "$(review_escalation_field '.escalation_id')" --arg rsha "$(review_escalation_field '.resolution.resolution_sha256')" \
     --arg lsha "$(jq -r '.resolution_sha256' <<< "$entry")" \
     '.version == $v and .escalation_id == $id and .resolution_sha256 == $rsha and .resolution_sha256 == $lsha
      and .review_status == "NOT_APPROVED" and .user_acceptance == "ACCEPT_CURRENT" and .verification.status == "PASS" and (.tree | type == "string" and length > 0)' \
     "$USER_ACCEPTANCE" >/dev/null 2>&1 || { echo "수용 기록이 대기 기록·원장과 맞지 않거나 검사 PASS 가 아님($USER_ACCEPTANCE)"; return 1; }
  tree="$(snapshot_worktree_tree)" || { echo "작업 트리 스냅샷 실패"; return 1; }
  [ "$tree" = "$(jq -r '.tree' "$USER_ACCEPTANCE")" ] || { echo "수용·검사 이후 작업 트리가 바뀜(수용 $(jq -r '.tree' "$USER_ACCEPTANCE" | cut -c1-12) / 지금 ${tree:0:12})"; return 1; }
  drift="$(review_escalation_drift | paste -sd, -)"
  [ -z "$drift" ] || { echo "수용 이후 바뀐 전제: $drift"; return 1; }
  return 0
}
user_acceptance_summary() {
  jq -r '"리뷰 미승인(\(.unresolved_issues | length)개 issue 미해결: \([.unresolved_issues[].id] | join(","))) / 사용자 수용 ACCEPT_CURRENT(에스컬레이션 \(.escalation_id)) / 검사 \(.verification.status)(TEST_CMD+LINT_CMD \(.verification.test_lint.status), 위험도 검증 \(.verification.risk_verify), unit 검사·targeted test 재실행 안 함) / tree \(.tree[0:12])"' "$USER_ACCEPTANCE"
}
