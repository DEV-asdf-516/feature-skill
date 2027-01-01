#!/usr/bin/env bash
# =============================================================
# DONE 뒤 사후 분석 보고서 — 비용·검증·실패 회고와 규칙 승격 "후보" (모델 호출 0회, 기존 기록의 결정론적 집계만)
# 파일 경로: .claude/skills/feature/scripts/post-run-report.sh   (source 전용 — feature-run.sh 가 로더·fast-check.sh 뒤에 읽는다)
#
# 산출물: $WORK_DIR/post-run-report.json 하나 —
#   {version, status:"DONE"|"USER_ACCEPTED_UNAPPROVED", outcome, source_fingerprint, source_reapprovals, source_acceptance, generated_at, reapprovals[], cost_summary, verification_summary, failure_analysis[], rule_candidates[]}
#   outcome 은 리뷰 승인·검증·사용자 위험 수용·원본 반영을 서로 다른 사실로 나눈다(review_status / verification_status / user_acceptance / apply_status / unresolved_issues).
#   USER_ACCEPTED_UNAPPROVED(리뷰 미승인 사용자 수용)의 보고서는 user-acceptance.json 을 읽는다 — DONE·승인됨이라고 쓰지 않는다.
#
# 이 파일이 하는 일과 하지 않는 일:
#   - 읽기만 한다: usage.jsonl(+ scripts/lib/telemetry.sh usage_summary 의 같은 숫자), run-state.json, fast-check/·units/<id>/unit-check/·risk-verify/ 의 history.jsonl,
#     units/<id>/targeted-test.history.jsonl, reviews/verify.history.jsonl, baseline-notice.json(feature-run.sh 가 정한 기준선 고지 — 다시 판정하지 않고 옮긴다), reviews/impl-attempt-*/reviewer-round-*.json, cli-anomalies.jsonl,
#     native-agent/origin-changes.jsonl(native 요청 중 원본 저장소 변경 경고 — native-agent-bridge.sh native_origin_check),
#     native-agent/requests/*.json(native 행의 수용 분류 — state·acceptance·rejection),
#     reapprovals.jsonl(DONE 이후 --reapprove 재승인 기록 — 행을 가공하지 않고 reapprovals 에 그대로 싣는다).
#     그 파일들을 다시 쓰거나 지우지 않고, 프로덕션 코드·git index·계약 문서·승인 지문을 건드리지 않는다. 쓰는 파일은 보고서 하나뿐이다.
#   - 멱등: 유효한 보고서가 이미 있고 source_fingerprint(승인 지문)와 source_reapprovals(reapprovals.jsonl 의 SHA256, 없으면 ABSENT)·source_baseline_notice(baseline-notice.json 의 지문)·source_parent_usage(collect 한 뒤의 부모 요약 + 이번 수집의 세션별 결과·실패 여부 지문 — 관측·결속·수집 결과가 없으면 ABSENT)·source_usage(보고서가 옮기는 usage_summary 결과의 지문)가 같으면 다시 만들지 않는다. generated_at 은 벽시계가 아니라 DONE 기록 시각이라
#     보고서를 치우고 다시 만들어도 같은 입력이면 같은 내용이 나온다(비용·이슈가 두 번 세어지지 않는다 — 매번 원본 기록에서 처음부터 집계한다).
#   - 실패해도 DONE 을 바꾸지 않는다: 호출자(post_run_report_ensure)가 경고와 진단 파일만 남긴다.
#   - 손상된 기록을 조용히 빼고 완전한 기록처럼 집계하지 않는다: JSON 객체로 읽을 수 없는 줄은 파일별로 세어 record_integrity 에 남기고(complete:false),
#     그 기록에서 나온 집계(verification_summary 의 각 항목·cost_summary)에 corrupt_records 를 붙인다. 손상(기록은 있었는데 읽지 못함)과 미관측(기록 자체가 없음)은 다르다.
#   - 관측되지 않은 값은 0 이 아니라 null/observed:false 다. 실행하지 않은 LLM 호출의 비용(반사실적 절감액)은 계산하지 않는다(unknown).
#   - 근본 원인을 지어내지 않는다: failure_analysis 의 candidate_cause 는 후보 분류일 뿐이고 root_cause 는 직접 증거가 없으면 "UNKNOWN" 이다.
#   - rule_candidates 는 후보 제시까지다. auto_promote 는 항상 false — 코드·conventions·검사 규칙을 고치는 것은 사용자가 고른 별도 작업이다.
#     후보는 '같은 오류'라는 근거가 기록에 있을 때만 만든다: 같은 규칙 id(진단 줄 맨 앞의 "[rule-id]")가 서로 다른 검사 실행에서 반복됐거나,
#     리뷰어가 같은 근거(basis_refs[0])로 서로 다른 issue 를 냈거나, 같은 issue 가 수정 뒤에도 남았을 때(UNRESOLVED_PREVIOUS). 같은 category 가 여러 번 나왔다는
#     것만으로는 만들지 않는다. 단일 Feature 의 기록만 보므로 Feature 간 반복 여부는 항상 "unverified" 다(전역 오류 DB 없음).
# =============================================================

POST_RUN_REPORT="$WORK_DIR/post-run-report.json"
source "$(dirname "${BASH_SOURCE[0]}")/lib/worktree/product-acceptance.sh" || return $?
POST_RUN_REPORT_VERSION=4      # 4: status 에 USER_ACCEPTED_UNAPPROVED, outcome, source_acceptance

_prr_jsonl() { # file... → JSON 객체로 읽히는 줄만 모은 배열. 읽지 못한 줄은 버리는 것이 아니라 _prr_corrupt 가 따로 센다(없는 파일 = 미관측)
  local f
  { for f in "$@"; do [ ! -f "$f" ] || cat "$f"; done; } | jq -R 'fromjson? | objects' | jq -cs '.'
}
_prr_corrupt() { # source file... → [{source, file, corrupt_lines}] — 비어 있지 않은데 JSON 객체로 읽을 수 없는 줄이 있는 파일만
  local source="$1" f n; shift
  for f in "$@"; do
    [ -f "$f" ] || continue
    n="$(jq -R 'select(length > 0) | (try (fromjson | type) catch "unreadable") | select(. != "object")' "$f" | grep -c . || true)"
    [ "${n:-0}" -eq 0 ] || jq -nc --arg source "$source" --arg f "$f" --argjson n "$n" '{source:$source, file:$f, corrupt_lines:$n}'
  done | jq -cs '.'
}
_prr_reviews() { # 리뷰어 출력(실제 호출분) → [{file, attempt, round, verdict, issues[]}]
  local f
  for f in "$WORK_DIR"/reviews/impl-attempt-*/reviewer-round-*.json; do
    [ -f "$f" ] || continue
    jq -c --arg f "$f" 'select(type=="object" and (.verdict|type=="string")) | {file:$f,
        attempt:($f | capture("impl-attempt-(?<a>[0-9]+)") | .a | tonumber), round:($f | capture("reviewer-round-(?<r>[0-9]+)") | .r | tonumber),
        verdict, issues:[(.issues // [])[] | {id, category, action, origin, basis_refs:(.basis_refs // []), code_refs:(.code_refs // [])}]}' "$f" 2>/dev/null || true
  done | jq -cs '.'
}
# 위반 진단의 규칙 id: 진단 줄 맨 앞의 "[rule-id]" 만 쓴다(프로젝트 검사기의 출력 형식을 추측해 파싱하지 않는다 — 이 형식이 없으면 공통성 미확인으로 남는다).
_prr_rule_signatures() { # source history.jsonl... → [{source, unit_id, seq, log, rule}]
  local source="$1" hist row log; shift
  for hist in "$@"; do
    [ -f "$hist" ] || continue
    while IFS= read -r row; do
      log="$(jq -r '.log' <<< "$row")"
      [ -f "$log" ] || continue
      grep -oE '^\[[A-Za-z0-9_.:/-]+\]' "$log" 2>/dev/null | sort -u | jq -R --arg source "$source" --argjson r "$row" \
        '{source:$source, unit_id:($r.unit_id // null), seq:$r.seq, log:$r.log, rule:.}'
    done < <(jq -R 'fromjson? | objects' "$hist" | jq -c 'select(.status=="VIOLATION")')
  done | jq -cs '.'
}

# 역할별 도구 출력 요약(DEC-013): native usage 행(source claude-native-transcript)의 raw_log 가 가리키는 Agent 전사를 읽는다(읽기 전용, 모델 0회).
# 같은 전사는 그 Agent 의 모든 호출을 담으므로 역할마다 경로당 한 번만 센다. 읽을 수 없거나 비었거나 JSON 객체 줄이 하나도 없는 전사는 transcripts_unavailable 로 세고 합계에 0 으로 넣지 않는다.
# 일부 줄만 해석되지 않은 전사는 합계에 넣되 transcripts_partial 로 센다 — 그 역할의 합계는 하한이다.
_prr_tool_output() { # usage-rows-json → stdout {ROLE: {transcripts, transcripts_partial, transcripts_unavailable, tool_result_bytes, by_tool, by_bash_command, read_repeats}}
  local role path one out='[]'
  while IFS=$'\t' read -r role path; do
    [ -n "$role" ] || continue
    one=null
    if [ -n "$path" ] && [ -r "$path" ]; then
      one="$(jq -Rcn '
        [inputs | select(test("\\S"))] as $lines | [$lines[] | fromjson? | objects] as $rows
        | if ($rows | length) == 0 then null else
        ($rows | [.[] | .message.content? | arrays | .[]]) as $c
        | (reduce ($c[] | select(.type? == "tool_use")) as $u ({}; .[$u.id] = {name: $u.name, cmd: ($u.input.command? // ""), file: ($u.input.file_path? // null)})) as $uses
        | [$c[] | select(.type? == "tool_result") | . as $r | ($uses[$r.tool_use_id] // {name: "unknown", cmd: "", file: null}) as $u
            | {name: $u.name, file: $u.file,
               word: (if $u.name == "Bash" then (($u.cmd | sub("^\\s*cd\\s+\\S+\\s*&&\\s*"; "") | split(" ")[0]) // "") else null end),
               bytes: (if ($r.content | type) == "string" then ($r.content | utf8bytelength) else ($r.content | tojson | utf8bytelength) end)}] as $res
        | {partial: (($lines | length) > ($rows | length)),
           tool_result_bytes: ([$res[].bytes] | add // 0),
           by_tool: (reduce $res[] as $x ({}; .[$x.name] += $x.bytes)),
           by_bash_command: (reduce ($res[] | select(.name == "Bash")) as $x ({}; .[$x.word] += $x.bytes)),
           read_repeats: ([$res[] | select(.name == "Read" and .file != null) | .file] | group_by(.) | map(select(length > 1)) | length)} end' "$path" 2>/dev/null)" || one=null
      [ -n "$one" ] || one=null
    fi
    out="$(jq -c --arg r "$role" --argjson o "$one" '. + [{role: $r, s: $o}]' <<< "$out")" || return 1
  done < <(jq -r '[.[] | select(.source == "claude-native-transcript") | [(.role // "legacy"), (.raw_log // "")]] | unique[] | @tsv' <<< "$1")
  jq -c 'def addm(a; b): reduce (b | to_entries[]) as $e (a; .[$e.key] += $e.value);
    group_by(.role) | map({key: .[0].role, value: ((map(.s | objects)) as $ok
      | {transcripts: ($ok | length), transcripts_partial: ([$ok[] | select(.partial)] | length), transcripts_unavailable: (map(select(.s == null)) | length),
         tool_result_bytes: (if ($ok | length) == 0 then null else ([$ok[].tool_result_bytes] | add) end),
         by_tool: (if ($ok | length) == 0 then null else (reduce $ok[] as $s ({}; addm(.; $s.by_tool))) end),
         by_bash_command: (if ($ok | length) == 0 then null else (reduce $ok[] as $s ({}; addm(.; $s.by_bash_command))) end),
         read_repeats: (if ($ok | length) == 0 then null else ([$ok[].read_repeats] | add) end)})}) | from_entries' <<< "$out"
}

_prr_baseline_notice() { # stdout: feature-run.sh 가 쓴 baseline-notice.json 을 그대로 옮긴 객체 — 다시 판정하지 않는다. 없거나 읽을 수 없으면 '확인할 수 없음'(검사했다고 적지 않는다)
  local notice="$WORK_DIR/baseline-notice.json"
  jq -cse 'select(length == 1) | .[0] | select(type == "object" and has("configured") and has("applicable") and has("unchecked_reason"))
          | {configured, status, phase, checked_at, commands, applicable, unchecked_reason}' "$notice" 2>/dev/null \
    || jq -nc --arg f "$notice" '{configured: null, status: null, phase: null, checked_at: null, commands: null, applicable: false,
         unchecked_reason: "기준선 고지(\($f))가 없거나 읽을 수 없다 — 기존 실패(TEST_CMD·LINT_CMD)를 검사했는지 확인할 수 없다"}'
}

post_run_report_write() { # 성공하면 0(새로 만들었으면 한 줄 요약 출력, 이미 있으면 무출력), 실패하면 1(사유는 stderr)
  local state="$WORK_DIR/run-state.json" fp="" rs=ABSENT ua=ABSENT ua_json=null status done_at
  status="$(jq -r '.status // ""' "$state" 2>/dev/null)"
  case "$status" in
    DONE) ;;
    USER_ACCEPTED_UNAPPROVED)
      [ -f "$WORK_DIR/user-acceptance.json" ] || { echo "run-state.json 이 USER_ACCEPTED_UNAPPROVED 인데 user-acceptance.json 이 없다" >&2; return 1; }
      ua="$(sha256_stdin < "$WORK_DIR/user-acceptance.json")" || return 1
      ua_json="$(jq -c '.' "$WORK_DIR/user-acceptance.json")" || return 1;;
    *) echo "run-state.json 이 DONE·USER_ACCEPTED_UNAPPROVED 가 아니다 — 사후 분석은 종료 뒤에만 만든다" >&2; return 1;;
  esac
  [ ! -f "$WORK_DIR/approved.fingerprint" ] || fp="$(cat "$WORK_DIR/approved.fingerprint")" || return 1
  # 재승인 기록의 지문도 재사용 조건이다 — 재승인 중 수정자가 코드를 첫 승인 상태로 되돌리면 승인 지문이 옛 값과 같아져 재승인 비용·기록이 빠진 보고서가 재사용된다.
  # 필드가 없는 옛 보고서는 ABSENT 로 읽어, 재승인 기록이 없는 피처에서는 그대로 유효하다.
  [ ! -f "$WORK_DIR/reapprovals.jsonl" ] || rs="$(sha256_stdin < "$WORK_DIR/reapprovals.jsonl")" || return 1
  # 부모 오케스트레이터 원장(parent-usage.jsonl)을 재사용 판정보다 먼저 갱신하고(scripts/lib/parent-usage.sh — 전사 읽기 전용, 모델 0회) 그 원장으로 부모 요약을 만든다.
  # 재사용 조건은 원장 바이트가 아니라 '현재 부모 관측'의 지문이다: 부모 요약(귀속·공유·창 안 미귀속 블록, 결속 세션의 미관측·재관측 불가 상태)과 이번 수집의 세션별 결과
  # (관측/미관측·요청 수·재관측 못 한 행 수·파싱 통계, 수집 실패 여부) — 늦게 관측된 요청·결속 세션 변화뿐 아니라 원장 행이 그대로인 채 전사를 지금 읽지 못하는 경우도 반영한다.
  # 관측도 결속도 수집 결과도 없으면 ABSENT(옛 보고서·부모 없는 피처와 같다). 수집 실패는 경고만 하고 보고서의 parent.collection 에 failed 로 남는다(0 이나 정상 관측이 아님).
  local parent_fid parent_sum='null' pu=ABSENT pcol='null' collect_out
  if declare -F usage_collect >/dev/null; then
    collect_out="$(usage_collect "${ROOT:-$PWD}" "$WORK_DIR" 2>/dev/null)" || collect_out='{"parent":{"failed":true,"sessions":[]},"native":{"failed":true,"issues":[]}}'
    pcol="$(jq -c '.parent | {failed, sessions: [.sessions[] | {session_id, status, requests, not_reobserved, unobserved_reason, parse_stats, incomplete}]}' <<< "$collect_out")" || return 1
    if [ "$(jq '.failed' <<< "$pcol")" = true ]; then
      echo "[WARN] 부모 오케스트레이터 사용량 수집 실패(parent-usage.jsonl 미갱신) — 부모 비용은 미관측으로 남는다(0 달러 아님)" >&2
    fi
    parent_fid="$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null || true)"
    [ -z "$parent_fid" ] || parent_sum="$(parent_usage_summary "$WORK_DIR" "$parent_fid" "" "$(native_usage_verified_keys "$WORK_DIR")" 2>/dev/null)" || parent_sum='null'
    [ -n "$parent_sum" ] || parent_sum='null'
  fi
  if jq -ne --argjson s "$parent_sum" --argjson c "$pcol" '($s != null and ($s.main_orchestrator != null or (($s.unobserved_sessions // []) | length) > 0)) or ($c != null and ($c.failed or ($c.sessions | length) > 0))' >/dev/null 2>&1; then
    pu="$(jq -cnS --argjson s "$parent_sum" --argjson c "$pcol" '{summary: ($s | if . == null then null else del(.hook_deliveries) end), collection: $c}' | sha256_stdin)" || return 1
  fi
  # 재관측(usage-collect.sh)으로 보정된 호출과 열린 재관측 사유도 재사용 조건이다 — 종료 뒤 늦게 확인된 요청이 옛 보고서에 가려지지 않는다. 둘 다 없으면 ABSENT.
  local nu=ABSENT native_obs
  native_obs="$(_prr_jsonl "$WORK_DIR/usage.jsonl" | jq -cS --argjson c "${collect_out:-null}" '{revisions: [.[] | objects | select((.observation_revision // 0) > 0) | [.invocation_id, .observation_revision]], issues: ($c.native.issues // [])}')" || return 1
  [ "$native_obs" = '{"issues":[],"revisions":[]}' ] || nu="$(sha256_stdin <<< "$native_obs")" || return 1
  local usage_rows usage_sum usage_clean su
  usage_rows="$(_prr_jsonl "$WORK_DIR/usage.jsonl")" || return 1
  # scripts/lib/telemetry.sh usage_summary — 종료 보고·usage-summary.json 과 같은 함수(숫자를 따로 계산하지 않는다). 그 함수는 파일 전체를 한 번에 파싱하므로 읽을 수 없는 줄이
  # 하나라도 있으면 실패한다 — 그때는 읽힌 줄만 담은 임시 사본으로 같은 함수를 부르고, 빠진 줄은 아래 record_integrity·cost_summary 가 드러낸다(0 달러로 세지 않는다).
  if [ "$(_prr_corrupt usage "$WORK_DIR/usage.jsonl" | jq 'length')" -gt 0 ]; then
    usage_clean="$POST_RUN_REPORT.usage.tmp"
    jq -c '.[]' <<< "$usage_rows" > "$usage_clean" || return 1
    usage_sum="$(usage_summary "$usage_clean")" || { rm -f "$usage_clean"; return 1; }
    rm -f "$usage_clean"
  else
    usage_sum="$(usage_summary)" || return 1
  fi
  # 보고서가 옮겨 적는 요약(자식 합계·main_orchestrator·explore·feature_total)의 지문도 재사용 조건이다 — 수집 시각·실행마다 달라지는 카운터는 요약에 없다
  su="$(jq -cS '.' <<< "$usage_sum" | sha256_stdin)" || return 1
  # 기준선 고지(baseline-notice.json)의 지문도 재사용 조건이다 — DONE 뒤 재실행에서 PATH 등이 바뀌어 고지가 달라지면 캐시된 보고서가 옛 '검사함'을 말하지 않게 다시 만든다
  local baseline_notice bn
  baseline_notice="$(_prr_baseline_notice)" || return 1
  bn="$(jq -cS '.' <<< "$baseline_notice" | sha256_stdin)" || return 1
  local pa pa_sha pa_archive=""
  [ "$status" != USER_ACCEPTED_UNAPPROVED ] || pa_archive="$(jq -r 'if .apply_status=="APPLIED_UNAPPROVED" then .apply_record // "" else "" end' <<< "$ua_json")"
  pa="$(product_acceptance_report "$PWD" "$pa_archive")" || pa='{"status":"INVALID","accepted":false,"note":"제품 인수 계약을 읽지 못함"}'
  pa_sha="$(sha256_stdin <<< "$pa")" || return 1
  # 수용 기록(user-acceptance.json — 반영 뒤 apply_status 가 바뀐다)의 지문도 재사용 조건이다
  if [ -f "$POST_RUN_REPORT" ] && jq -e --argjson v "$POST_RUN_REPORT_VERSION" --arg fp "$fp" --arg rs "$rs" --arg ua "$ua" --arg st "$status" --arg pu "$pu" --arg nu "$nu" --arg su "$su" --arg bn "$bn" --arg pa_sha "$pa_sha" \
       '.version==$v and .status==$st and (.source_fingerprint // "")==$fp and (.source_reapprovals // "ABSENT")==$rs and (.source_acceptance // "ABSENT")==$ua and (.source_parent_usage // "ABSENT")==$pu and (.source_native_usage // "ABSENT")==$nu and (.source_usage // "ABSENT")==$su and (.source_baseline_notice // "ABSENT")==$bn and .source_product_acceptance==$pa_sha' "$POST_RUN_REPORT" >/dev/null 2>&1; then
    return 0
  fi
  done_at="$(jq -r '.updated_at // ""' "$state")" || return 1
  local unit_checks tests fast risk verify reviews units verify_labels signatures corrupt anomalies=0 origin_changes native_requests reapprovals
  local unit_hist=() test_hist=() native_request_files=() d
  for d in "$WORK_DIR"/units/*/; do
    [ -d "$d" ] || continue
    unit_hist+=("${d}unit-check/history.jsonl"); test_hist+=("${d}targeted-test.history.jsonl")
  done
  # 보고서의 모든 행 기반 계산(cost(rows)·워커 수정 턴·리뷰어·model_invocations_total)은 usage_summary 와 같은 멱등 묶음(USAGE_JQ_DEFS usage_dedup)의 행을 쓴다.
  # 위 임시 사본은 묶기 전 행이다 — usage_summary 가 duplicate_usage_rows 를 세려면 원 행이 필요하다.
  usage_rows="$(jq -c "$USAGE_JQ_DEFS"' usage_dedup' <<< "$usage_rows")" || return 1
  # native 요청 기록(수용 분류용) — 한 번에 읽는다. 디렉터리가 없거나 비어 있으면 빈 배열
  for d in "$WORK_DIR"/native-agent/requests/*.json; do [ ! -f "$d" ] || native_request_files+=("$d"); done
  native_requests='[]'
  [ "${#native_request_files[@]}" -eq 0 ] || native_requests="$(jq -cs '[.[] | objects]' "${native_request_files[@]}")" || return 1
  unit_checks="$(_prr_jsonl ${unit_hist[@]+"${unit_hist[@]}"})" || return 1
  tests="$(_prr_jsonl ${test_hist[@]+"${test_hist[@]}"})" || return 1
  fast="$(_prr_jsonl "$WORK_DIR/fast-check/history.jsonl")" || return 1
  risk="$(_prr_jsonl "$WORK_DIR/risk-verify/history.jsonl")" || return 1
  origin_changes="$(_prr_jsonl "$WORK_DIR/native-agent/origin-changes.jsonl")" || return 1
  reapprovals="$(_prr_jsonl "$WORK_DIR/reapprovals.jsonl")" || return 1
  verify="$(_prr_jsonl "$WORK_DIR/reviews/verify.history.jsonl")" || return 1
  reviews="$(_prr_reviews)" || return 1
  corrupt="$( { _prr_corrupt usage "$WORK_DIR/usage.jsonl"; _prr_corrupt unit_check ${unit_hist[@]+"${unit_hist[@]}"}; _prr_corrupt targeted_test ${test_hist[@]+"${test_hist[@]}"}
                _prr_corrupt fast_check "$WORK_DIR/fast-check/history.jsonl"; _prr_corrupt risk_verify "$WORK_DIR/risk-verify/history.jsonl"
                _prr_corrupt final_verify "$WORK_DIR/reviews/verify.history.jsonl"; _prr_corrupt native_origin "$WORK_DIR/native-agent/origin-changes.jsonl"
                _prr_corrupt reapprovals "$WORK_DIR/reapprovals.jsonl"; } | jq -cs 'add // []')" || return 1
  units='[]'; [ ! -f "$WORK_DIR/implementation-units.lock.json" ] || units="$(jq -c '[.units[].id]' "$WORK_DIR/implementation-units.lock.json")" || return 1
  # verify 단계의 worker-fix(최종 테스트·위험도 검증 실패 수정)는 unit 워커 턴과 label 접두(worker-)가 같다 — 원문 로그가 reviews/ 에 있는 것으로 구분한다
  verify_labels="$( { for d in "$WORK_DIR"/reviews/worker-*.log; do [ -f "$d" ] || continue; basename "$d" .log; done; } | jq -R . | jq -cs '.')" || return 1
  signatures="$( { _prr_rule_signatures unit_check ${unit_hist[@]+"${unit_hist[@]}"}; _prr_rule_signatures fast_check "$WORK_DIR/fast-check/history.jsonl"
                   _prr_rule_signatures risk_verify "$WORK_DIR/risk-verify/history.jsonl"; } | jq -cs 'add // []')" || return 1
  [ ! -f "$WORK_DIR/cli-anomalies.jsonl" ] || anomalies="$(grep -c . "$WORK_DIR/cli-anomalies.jsonl" || true)"
  # worker_sessions 의 교체 기록: 저널(worker-session.json)의 rotations 를 그대로 옮긴다 — 저널이 없으면 빈 입력(/dev/null)을 읽어 [] 가 된다
  local journal="$WORK_DIR/worker-session.json"; [ -f "$journal" ] || journal=/dev/null
  # 최적화 설정(비교 실험의 조건) — 이 러너 프로세스가 본 설정·환경 값을 그대로 적는다(빈 값 = 설정 없음 → null). 실행 중인 부모 세션의 값이라는 증거가 아니다.
  # 보고서 생성은 claude CLI 를 실행하지 않는다(재승인 등 흐름의 CLI 호출 수를 바꾸지 않게 status 의 버전 조회는 CLAUDE_BIN=false 로 막는다).
  # 그래서 설치 버전은 관측하지 않은 것으로 적는다(전사의 과거 세션 버전으로 대신하지 않는다) — 현재 설치 버전은 compact-policy.sh status 가 CLI 로 확인한다.
  local opt_settings cp_status=null cp_text
  if [ -f "${SKILL_DIR:-}/scripts/compact-policy.sh" ]; then
    if cp_text="$(CLAUDE_BIN=false CLAUDE_PROJECT_DIR="${CLAUDE_PROJECT_DIR:-${LAUNCH_ROOT:-${ROOT:-$PWD}}}" bash "$SKILL_DIR/scripts/compact-policy.sh" status 2>/dev/null)" && [ -n "$cp_text" ]; then
      cp_status="$(jq -nc --arg t "$cp_text" '{claude_version: "unobserved",
        claude_version_reason: "보고서 생성은 claude CLI 를 실행하지 않아 설치 버전을 관측하지 않았다 — compact-policy.sh status 로 확인",
        status_lines: ($t | split("\n") | map(select(startswith("claude 버전:") | not)))}')" || cp_status=null
    fi
  fi
  opt_settings="$(jq -nc --argjson cps "$cp_status" --arg dm "${FEATURE_DELIVERY_MODE-}" --arg toc "${FEATURE_TOOL_OUTPUT_COMPACT-}" --arg rp "${WORKER_SESSION_ROTATE_POLICY-}" \
    --arg fmax "${FEATURE_MAX_COST_USD-}" --arg fwarn "${FEATURE_WARN_COST_USD-}" --arg rmax "${ROLE_MAX_COST_USD-}" --arg rwarn "${ROLE_WARN_COST_USD-}" \
    --arg up "${COST_BUDGET_UNOBSERVED_POLICY-}" --arg ocw "${ORCHESTRATOR_AUTO_COMPACT_WINDOW-}" --arg acw "${CLAUDE_CODE_AUTO_COMPACT_WINDOW-}" '
    def v: if . == "" then null else . end;
    {FEATURE_DELIVERY_MODE: ($dm | v), FEATURE_TOOL_OUTPUT_COMPACT: ($toc | v), WORKER_SESSION_ROTATE_POLICY: ($rp | v),
     budget: {FEATURE_MAX_COST_USD: ($fmax | v), FEATURE_WARN_COST_USD: ($fwarn | v), ROLE_MAX_COST_USD: ($rmax | v), ROLE_WARN_COST_USD: ($rwarn | v),
              COST_BUDGET_UNOBSERVED_POLICY: ($up | v)},
     compaction: {ORCHESTRATOR_AUTO_COMPACT_WINDOW: ($ocw | v), CLAUDE_CODE_AUTO_COMPACT_WINDOW: ($acw | v),
                  view: "러너 프로세스의 설정·환경 값 — 실행 중인 부모 세션에 적용된 값이라는 증거가 아니다",
                  policy_status: ($cps // {status: "unobserved", reason: "compact-policy.sh status 를 실행하지 못했다(0 이나 미설정이 아니라 미관측)"})},
     note: "null = 설정 없음(기본 동작). 이 값은 비교 조건 기록이고 효과·절감의 근거가 아니다"}')" || return 1

  local tool_output
  tool_output="$(_prr_tool_output "$usage_rows")" && [ -n "$tool_output" ] || tool_output='null'
  jq -n --argjson v "$POST_RUN_REPORT_VERSION" --arg fp "$fp" --arg rs "$rs" --arg pu "$pu" --arg nu "$nu" --arg su "$su" --arg bn "$bn" --arg done_at "$done_at" --argjson native_requests "$native_requests" \
    --argjson usage "$usage_rows" --argjson sum "$usage_sum" --argjson unit_checks "$unit_checks" --argjson tests "$tests" --argjson fast "$fast" \
    --argjson risk "$risk" --argjson verify "$verify" --argjson reviews "$reviews" --argjson units "$units" --argjson verify_labels "$verify_labels" \
    --argjson signatures "$signatures" --argjson corrupt "$corrupt" --argjson anomalies "${anomalies:-0}" --arg run_status "$status" --arg ua "$ua" --argjson ua_json "$ua_json" --argjson origin "$origin_changes" --argjson reapprovals "$reapprovals" --slurpfile state "$state" --slurpfile ws "$journal" \
    --argjson unit_check_on "$(unit_check_configured && echo true || echo false)" --argjson fast_check_on "$(fast_check_configured && echo true || echo false)" \
    --argjson risk_on "$(risk_verify_configured && echo true || echo false)" --argjson parent "$parent_sum" --argjson pcol "$pcol" --argjson opt_settings "$opt_settings" \
    --argjson tool_output "$tool_output" --argjson baseline_notice "$baseline_notice" --argjson pa "$pa" --arg pa_sha "$pa_sha" "$USAGE_JQ_DEFS"'
    # 비용 지표는 usage_summary 와 같은 정의다: reported = Σ cost_usd(provider 보고), estimated = Σ estimated_cost_usd(가격표 환산), 둘 다 null 인 행은 unknown(0 달러 아님)
    def cost(rows): {
      invocations: (rows | length),
      reported_cost_usd: (rows | map(.cost_usd // 0) | add // 0),
      estimated_cost_usd: (rows | map(.estimated_cost_usd // 0) | add // 0),
      combined_cost_usd_estimate: (rows | map((.cost_usd // 0) + (.estimated_cost_usd // 0)) | add // 0),
      cost_unknown_invocations: (rows | map(select(usage_cost_unknown)) | length)
    };
    def pick_cost: {invocations, reported_cost_usd, estimated_cost_usd, combined_cost_usd_estimate, cost_unknown_invocations};
    # worker_sessions 의 세대·unit 지표 — usage_summary 묶음(metrics)의 값을 옮기기만 한다(다시 계산하지 않는다)
    # api_requests 는 묶음의 행이 모두 claude_native 일 때만 num_turns(API 요청 수)다 — 다른 backend 의 num_turns 는 뜻이 달라 이 이름으로 옮기지 않는다
    def pick_session: {invocations, api_requests: (if .backends == ["claude_native"] then .num_turns else null end), api_requests_unobserved_invocations: .num_turns_unobserved_invocations,
                       cache_read, cache_write, output, estimated_cost_usd, cost_unknown_invocations, usage_unobserved_invocations,
                       context_peak_max, context_compactions, compaction_pre_tokens_max};
    def tally(rows): {runs: (rows | length), pass: (rows | map(select(.status=="PASS")) | length), violation: (rows | map(select(.status=="VIOLATION")) | length),
                      error: (rows | map(select(.status=="ERROR")) | length), needs_user: (rows | map(select(.status=="NEEDS_USER")) | length)};
    def secs(rows): (rows | map(.duration_sec // 0) | add // 0);
    def bad(src): ($corrupt | map(select(.source==src) | .corrupt_lines) | add // 0);
    ($state[0]) as $st
    # native 수용 분류: 묶은 native 행마다 요청 기록(request_id)으로 — 요청 없음 → request_missing / REJECTED → rejected / acceptance 있음 → accepted /
    # VALIDATOR(수용 단계 없음) → no_accept_path / 그 밖 → consumed_not_accepted(게이트 중단·수용 전 중단)
    | ($native_requests | map({key: (.request_id // ""), value: .}) | from_entries) as $req_by_id
    | [$usage[] | select(usage_backend_key == "claude_native") | $req_by_id[.request_id // ""] as $r
        | if $r == null then {class: "request_missing"}
          elif $r.state == "REJECTED" then {class: "rejected", code: ($r.rejection.code // null)}
          elif $r.acceptance != null then {class: "accepted"}
          elif $r.role == "VALIDATOR" then {class: "no_accept_path"}
          else {class: "consumed_not_accepted"} end] as $native_cls
    | ($usage | map(.request_id // empty)) as $usage_request_ids
    | ($native_requests | map(select(.state == "REJECTED" and ((.request_id // "") as $id | $usage_request_ids | index($id) | not)))) as $rejected_unbound
    | ($usage | map(select(.role=="WORKER"))) as $w
    | ($w | map(select((.label // "") | startswith("test-fix-")))) as $unit_fix
    | ($w | map(select((.label // "") | startswith("check-fix-")))) as $check_fix
    | ($w | map(select((.label // "") | startswith("review-gap-")))) as $gap_fix
    | ($w | map(select((.label // "") as $l | ($verify_labels | index($l)) != null))) as $verify_fix
    | ($usage | map(select(.role=="REVIEWER"))) as $rv
    | ($reviews | map(select(.verdict=="REQUEST_CHANGES"))) as $rc
    | ([$rc[] | . as $r | .issues[] | . + {file:$r.file, attempt:$r.attempt, round:$r.round}]) as $issues
    | ($st.history // []) as $hist
    | ($tests | map(select(.status=="FAIL"))) as $test_fail
    | ($verify | map(select(.status=="FAIL"))) as $verify_fail
    | (($unit_checks + $fast + $risk) | map(select(.status=="ERROR"))) as $check_errors
    | ($hist | map(select(.status=="NEED_USER")) | group_by(.reason) | map({reason: .[0].reason, count: length})) as $need_user
    | {
        version: $v, status: $run_status,
        outcome: ((if $run_status == "DONE" then
            {review_status: "APPROVED", verification_status: "PASS", user_acceptance: "NOT_APPLICABLE", apply_status: "NOT_APPLIED",
             unresolved_issues: [], summary: "리뷰 승인 / 최종 검사 통과 / 원본 미반영(finalize 전)",
             apply_status_note: "보고서는 DONE 시점에 만든다 — 원본 반영 결과는 finalize 출력과 <원본>/.agent-work/archive/worktree/<id>/*/finalize.json 이 기준이다"}
          else
            ($ua_json.apply_status // "NOT_APPLIED") as $ap
            | {review_status: ($ua_json.review_status // "NOT_APPROVED"), verification_status: ($ua_json.verification.status // "UNKNOWN"),
               verification: $ua_json.verification, user_acceptance: ($ua_json.user_acceptance // "ACCEPT_CURRENT"), apply_status: $ap,
               apply_record: ($ua_json.apply_record // null), escalation_id: $ua_json.escalation_id,
               unresolved_issues: [($ua_json.unresolved_issues // [])[] | {id, category, required_outcome, code_refs}],
               summary: "검사 \(if ($ua_json.verification.status // "") == "PASS" then "통과" else ($ua_json.verification.status // "미확인") end) / 리뷰 미승인 / 사용자 예외 수용 / \(if $ap == "APPLIED_UNAPPROVED" then "원본 반영 완료" else "원본 미반영" end)"}
          end) + {product_acceptance:$pa} | .summary += " / 제품 수동 인수 \($pa.status)"),
        source_product_acceptance:$pa_sha,
        source_fingerprint: (if $fp == "" then null else $fp end),
        source_reapprovals: $rs,
        source_acceptance: $ua,
        source_parent_usage: $pu,
        source_native_usage: $nu,
        source_usage: $su,
        source_baseline_notice: $bn,
        generated_at: (if $done_at == "" then null else $done_at end),
        generated_at_note: "종료(DONE·USER_ACCEPTED_UNAPPROVED) 기록 시각(run-state.json) — 같은 입력으로 다시 만들어도 같은 값이다",
        record_integrity: {
          complete: (($corrupt | length) == 0), corrupt: $corrupt,
          note: (if ($corrupt | length) == 0 then "집계에 쓴 실행 기록(JSONL)의 모든 줄을 읽었다. 기록 자체가 없는 항목은 손상이 아니라 미관측이다(각 항목의 observed·runs 참고)"
                 else "읽을 수 없는 기록 줄이 있다 — 아래 집계는 읽힌 줄만 센 것이고 완전한 기록이 아니다(해당 항목의 corrupt_records > 0). 누락된 실행이 통과·실패 어느 쪽인지 추정하지 않는다" end)
        },
        reapprovals: $reapprovals,
        cost_summary: {
          source: "usage.jsonl — 러너가 띄운 child CLI invocation 만(대화형 오케스트레이터 자체 비용은 범위 밖). usage_summary 와 같은 집계",
          scope: $sum.scope, main_orchestrator: $sum.main_orchestrator,
          duplicate_usage_rows: $sum.duplicate_usage_rows, failed_invocations: $sum.failed_invocations,
          pricing_assumptions: $sum.pricing_assumptions, num_turns_by_backend: $sum.num_turns_by_backend,
          native_acceptance: {
            accepted: ($native_cls | map(select(.class == "accepted")) | length),
            consumed_not_accepted: ($native_cls | map(select(.class == "consumed_not_accepted")) | length),
            no_accept_path: ($native_cls | map(select(.class == "no_accept_path")) | length),
            rejected: ($native_cls | map(select(.class == "rejected")) | length),
            rejected_codes: ($native_cls | map(select(.class == "rejected") | .code // empty) | unique),
            request_missing: ($native_cls | map(select(.class == "request_missing")) | length),
            rejected_unbound_requests: {requests: ($rejected_unbound | length), codes: ($rejected_unbound | map(.rejection.code // empty) | unique)},
            note: "native 행(호출) 수의 분류다. rejected = 출처가 결속된 불수용 실행(사용량은 합계에 포함, 수용·성공 수에는 불포함) / rejected_unbound_requests = 사용량 출처 미결속 거부 요청(합계 미포함 — 건수만)"
          },
          observed: (if ($usage | length) == 0 then null
                     else ($sum | {invocations, reported_cost_usd, estimated_cost_usd, combined_cost_usd_estimate, cost_unknown_invocations, usage_unobserved_invocations, incomplete_invocations, partial_cost_invocations, advisor_requests, known_advisor_estimated_cost_usd, unknown_components, cost_unknown_reasons, pricing_bases}) end),
          # usage.jsonl 의 읽을 수 없는 줄 = 호출은 있었는데 비용·횟수를 읽지 못한 것. 그때 이 절의 모든 합계·횟수는 읽힌 줄만 센 하한값이다(빠진 줄을 0 달러로 더한 값이 아니다)
          unreadable_usage_records: bad("usage"),
          totals_are_lower_bound: (bad("usage") > 0 or ($sum.incomplete_invocations // 0)>0),
          by_role: (($sum.by_role // {}) | map_values(pick_cost)),
          by_model: (($sum.by_model // {}) | map_values(pick_cost)),
          worker_fix_turns: {
            unit_fix: cost($unit_fix), fast_check_fix: cost($check_fix), verify_fix: cost($verify_fix), review_gap: cost($gap_fix),
            total: cost($unit_fix + $check_fix + $verify_fix + $gap_fix),
            note: "unit_fix = unit 의 targeted test 실패·Unit 정적 검사 위반 수정 턴(한 턴이 둘을 함께 고친다) / verify_fix = 최종 테스트·위험도 검증 실패 수정 턴"
          },
          reviewer: (cost($rv) + {re_invocations: ([($rv | length) - 1, 0] | max), re_invocation_cost: (cost($rv[1:]) | del(.invocations))}),
          fixer: cost($usage | map(select(.role=="FIXER"))),
          model_invocations_total: ($usage | length),
          corrupt_records: bad("usage"),
          duration: {
            model_invocation_ms_observed: ($usage | map(.duration_ms // 0) | add // 0),
            model_invocation_duration_unobserved: ($usage | map(select(.duration_ms == null)) | length),
            deterministic_verification_sec: (secs($unit_checks) + secs($tests) + secs($fast) + secs($risk) + secs($verify)),
            first_recorded_at: ($hist | first | .at // null), done_at: (if $done_at == "" then null else $done_at end),
            note: "first_recorded_at → done_at 은 사용자 대기 시간을 포함한다. 실행 기록이 없는 구간의 시간은 0 이 아니라 미관측이다"
          },
          cost_note: (($sum.cost_note // (if bad("usage") > 0 then "usage.jsonl 에 읽을 수 있는 줄이 없음 — 비용 미관측(0 달러 아님)" else "usage.jsonl 없음 — 비용 미관측(0 달러 아님)" end))
                      + " / CLI 구독 사용량과 API 환산 추정 비용은 같은 값이 아니다"
                      + (if bad("usage") > 0 then " / usage.jsonl 에 읽을 수 없는 줄 \(bad("usage"))개 — 그 호출의 비용·횟수는 미관측이고 위 합계는 읽힌 줄만의 하한값이다" else "" end)),
          counterfactual_savings: {
            usd: null, status: "unknown",
            note: "기계적 검증이 막은 지점의 횟수만 관측값이다. 그때 실행되지 않은 LLM 호출의 비용은 관측할 수 없으므로 절감액을 계산하지 않는다",
            blocked_before_llm_review: {
              unit_check_violations: ($unit_checks | map(select(.status=="VIOLATION")) | length),
              fast_check_violations: ($fast | map(select(.status=="VIOLATION")) | length),
              risk_verify_violations: ($risk | map(select(.status=="VIOLATION")) | length)
            }
          },
          # 부모 오케스트레이터(parent-usage.jsonl — scripts/lib/parent-usage.sh parent_usage_summary). 자식 합계에 섞지 않는다.
          parent: ((if $parent == null or $parent.status == "unobserved"
                   then {status: "unobserved", unobserved_sessions: ($parent.unobserved_sessions // []),
                         note: "이 피처에 귀속되는 부모 요청 행이 없다 — 0 달러가 아니라 미관측이다"}
                   else $parent end) + {collection: $pcol}),
          feature_total: ($sum.feature_total // null), explore: ($sum.explore // null),
          combined_known_cost_usd_estimate: $sum.feature_total.confirmed_cost_usd,
          combined_known_cost_note: "feature_total.confirmed_cost_usd 와 같은 값(자식 combined 추정 + 부모 귀속 추정 + Explore 귀속 추정, 각각 보조 호출의 확인액 포함). 아래 값은 더하지 않았다(0 달러 아님) — API 표준 요금 환산 추정치이고 실제 청구액이 아니다",
          not_included: {parent_shared: ($parent.main_orchestrator.shared // null), parent_unattributed_in_window: ($parent.main_orchestrator.unattributed_in_window // null),
                         explore_shared: ($sum.explore.shared // null), explore_unattributed: ($sum.explore.unattributed // null),
                         parent_unobserved_sessions: ($parent.unobserved_sessions // []), child_cost_unknown_invocations: ($sum.cost_unknown_invocations // 0),
                         parent_cost_unknown_requests: ($parent.main_orchestrator.attributed.cost_unknown_requests // null),
                         parent_auxiliary_cost_unknown_iterations: ($parent.main_orchestrator.attributed.auxiliary.cost_unknown_iterations // null),
                         parent_auxiliary_estimated_cost_usd_in_combined: ($parent.main_orchestrator.attributed.auxiliary.estimated_cost_usd // null)},
          # 역할 프롬프트 전달량(usage 행의 prompt_bytes·WORKER delivery — 측정만, 프롬프트·스키마·검사기·지문은 바꾸지 않는다). bytes 는 토큰이 아니다
          role_prompt_delivery: ([$usage | group_by(.role // "legacy")[] | (.[0].role // "legacy") as $role
            | ([.[] | .prompt_bytes | numbers]) as $pb
            | {key: $role, value: ({invocations: length, prompt_bytes_total: ($pb | add // 0), prompt_bytes_mean: (if ($pb | length) == 0 then null else (($pb | add) / ($pb | length)) end),
                prompt_bytes_unobserved: (length - ($pb | length))}
               + (if $role == "WORKER" then
                    (([.[] | .delivery | objects]) as $d
                    | {delivery: {records: ($d | length),
                                  rules: ($d | map(.rules.mode // "none") | group_by(.) | map({key: .[0], value: length}) | from_entries),
                                  reference: ($d | map(.reference.mode // "none") | group_by(.) | map({key: .[0], value: length}) | from_entries),
                                  reference_omitted_blocks: ($d | map(.reference.omitted | numbers) | add // 0),
                                  context: ($d | map(.context.mode // "none") | group_by(.) | map({key: .[0], value: length}) | from_entries)}})
                  else {} end)
               # 블록 종류별 전달(delivery.blocks — DEC-007·DEC-011): 모드별 개수와 실은·생략한 바이트. 더할 숫자가 없으면 null(0 아님)
               + (if $role == "WORKER" or $role == "REVIEWER" then
                    {blocks_by_kind: ([.[] | .delivery.blocks? | arrays | .[]] | group_by(.kind)
                      | map({key: .[0].kind,
                             value: {full: (map(select(.mode == "full")) | length), omitted: (map(select(.mode == "omitted")) | length),
                                     changed: (map(select(.mode == "changed")) | length), removed: (map(select(.mode == "removed")) | length),
                                     delivered_bytes: ([.[] | select(.mode == "full" or .mode == "changed") | .bytes | numbers] | if length == 0 then null else add end),
                                     omitted_bytes: ([.[] | select(.mode == "omitted") | .bytes | numbers] | if length == 0 then null else add end)}})
                      | from_entries)}
                  else {} end))}] | from_entries),
          # 역할별 도구 출력(native 전사 — 읽을 수 없는 전사는 transcripts_unavailable 로 세고 0 으로 채우지 않는다). bytes 는 토큰이 아니다
          tool_output: $tool_output
        },
        optimization_settings: $opt_settings,
        worker_sessions: {
          source: "usage_summary 의 by_worker_generation·by_unit(usage.jsonl 집계와 같은 숫자) + worker-session.json 의 rotations",
          generations: [($sum.by_worker_generation // {}) | to_entries[] | select(.key != "none")] | sort_by(.key | tonumber)
                       | map({generation: (.key | tonumber)} + (.value | pick_session)),
          units: [$units[] as $id | ($sum.by_unit // {})[$id] | select(. != null) | {unit_id: $id} + pick_session],
          rotations: (($ws[0] // {}).rotations // []),
          note: "native 워커 행만 세대·unit 표식(worker_generation·unit_id)을 갖는다 · 표식 없는 행(이 기능 이전 기록·다른 backend 의 워커·다른 역할)은 여기에 없다 · api_requests 는 묶음의 행이 모두 claude_native 일 때만 num_turns 합(API 요청 수)이고 아니면 null 이며, num_turns 가 null 인 행은 api_requests_unobserved_invocations 로 따로 센다"
        },
        verification_summary: {
          # 기준선 고지(feature-run.sh 의 baseline-notice.json 그대로) — unchecked_reason 은 기존 실패를 검사하지 않은 이유이고 null 일 때만 검사한 것이다
          baseline: $baseline_notice,
          unit: {
            units: ($units | length),
            unit_check: (tally($unit_checks) + {configured: $unit_check_on, corrupt_records: bad("unit_check"),
              by_unit: [$units[] as $id | ($unit_checks | map(select(.unit_id==$id))) as $r
                | {unit_id: $id, runs: ($r | length), violations: ($r | map(select(.status=="VIOLATION")) | length),
                   final_status: (if ($r | length) == 0 then "SKIPPED" else ($r | last | .status) end)}]}),
            targeted_test: (if ($tests | length) == 0 then {observed: false, corrupt_records: bad("targeted_test"),
                                  note: (if bad("targeted_test") > 0 then "실행 기록이 있으나 읽을 수 있는 줄이 없다 — 0 회가 아니라 손상" else "실행 기록 없음(이 기록이 생기기 전의 실행) — 0 회가 아니라 미관측" end)}
                            else {observed: true, corrupt_records: bad("targeted_test"), runs: ($tests | length), failures: ($test_fail | length),
                                  timeouts: ($tests | map(select(.status=="TIMEOUT")) | length), inconclusive: ($tests | map(select(.status=="INCONCLUSIVE")) | length),
                                  by_unit: [$units[] as $id | ($tests | map(select(.unit_id==$id))) as $r | select(($r | length) > 0)
                                    | {unit_id: $id, runs: ($r | length), failures: ($r | map(select(.status=="FAIL")) | length)}]} end),
            fix_turns: ($unit_fix | length)
          },
          feature: {
            fast_check: (tally($fast) + {configured: $fast_check_on, corrupt_records: bad("fast_check"), fix_turns: ($st.fast_check_retries // 0)}),
            review: {attempts: ($reviews | map(.attempt) | unique | length), reviewer_outputs: ($reviews | length),
                     approve: ($reviews | map(select(.verdict=="APPROVE")) | length), request_changes: ($rc | length), issues: ($issues | length),
                     invalid_output_stops: ($hist | map(select(.reason=="REVIEW_OUTPUT_INVALID")) | length)},
            risk_verify: (tally($risk) + {configured: $risk_on, corrupt_records: bad("risk_verify"),
              last: (if ($risk | length) == 0 then null else ($risk | last | {status, kind, risk_level, needs_human, checks, log}) end),
              note: "실행 기록이 없으면 위험도는 판정되지 않은 것이다(LOW 가 아니다)"}),
            final_verify: (if ($verify | length) == 0 then {observed: false, corrupt_records: bad("final_verify"), fix_budget_used: ($st.test_retries // 0),
                                 note: (if bad("final_verify") > 0 then "실행 기록이 있으나 읽을 수 있는 줄이 없다 — 0 회가 아니라 손상" else "실행 기록 없음 — 0 회가 아니라 미관측" end)}
                           else {observed: true, corrupt_records: bad("final_verify"), runs: ($verify | length), failures: ($verify_fail | length),
                                 timeouts: ($verify | map(select(.status=="TIMEOUT")) | length), inconclusive: ($verify | map(select(.status=="INCONCLUSIVE")) | length), fix_budget_used: ($st.test_retries // 0)} end)
          }
        },
        failure_analysis: ([
          (select(($test_fail | length) > 0) | {type: "UNIT_TEST_FAILURE", count: ($test_fail | length), evidence: ($test_fail | map(.log) | unique),
            candidate_cause: (if ($test_fail | group_by(.unit_id) | any(length > 1)) then "같은 unit 의 targeted test 가 수정 뒤에도 실패 — 구현 계약 불일치 가능성(실패 내용의 동일성은 확인하지 않았다)" else null end)}),
          (($unit_checks | map(select(.status=="VIOLATION"))) as $x | select(($x | length) > 0)
            | {type: "UNIT_CHECK_VIOLATION", count: ($x | length), evidence: ($x | map(.log) | unique), candidate_cause: "구현 중 해당 규칙 확인 누락 가능성"}),
          (($fast | map(select(.status=="VIOLATION"))) as $x | select(($x | length) > 0)
            | {type: "FAST_CHECK_VIOLATION", count: ($x | length), evidence: ($x | map(.log) | unique), candidate_cause: "unit 단계에서 걸리지 않은 규칙(전역 규칙이거나 Unit 정적 검사에 연결되지 않음) 가능성"}),
          (select(($issues | length) > 0) | {type: "REVIEW_ISSUE", count: ($issues | length), evidence: ($issues | map(.file) | unique),
            by_category: ($issues | group_by(.category) | map({category: .[0].category, count: length})), candidate_cause: null}),
          (($issues | map(select(.category=="SECURITY_OR_DATA_RISK"))) as $x | select(($x | length) > 0)
            | {type: "SECURITY_OR_DATA_RISK", count: ($x | length), evidence: ($x | map("\(.file)#\(.id)") | unique), candidate_cause: null}),
          (($risk | map(select(.status=="VIOLATION"))) as $x | select(($x | length) > 0)
            | {type: "RISK_VERIFY_VIOLATION", count: ($x | length), evidence: ($x | map(.log) | unique), risk_levels: ($x | map(.risk_level) | unique), candidate_cause: null}),
          (select(($verify_fail | length) > 0) | {type: "FINAL_VERIFY_FAILURE", count: ($verify_fail | length), evidence: ($verify_fail | map(.log) | unique),
            attribution: ($verify_fail | map(.attribution // null)), candidate_cause: null}),
          (([($unit_fix | length), ($check_fix | length), ($verify_fix | length)] | map(select(. > 1)) | length) as $n | select($n > 0)
            | {type: "REPEATED_WORKER_FIX", count: (($unit_fix + $check_fix + $verify_fix) | length), evidence: (($unit_fix + $check_fix + $verify_fix) | map(.label)), candidate_cause: null}),
          ((($hist | map(select(.status=="ENV_ERROR")) | length) + ($check_errors | length) + $anomalies) as $n | select($n > 0)
            | {type: "ENVIRONMENT_ERROR", count: $n, evidence: ($check_errors | map(.log) | unique),
               detail: {env_error_stops: ($hist | map(select(.status=="ENV_ERROR")) | length), check_execution_errors: ($check_errors | map({kind, log})), cli_exit_anomalies: $anomalies},
               candidate_cause: "실행 환경 문제(도구·CLI·검사 어댑터)"}),
          (select(($origin | length) > 0)
            | {type: "NATIVE_ORIGIN_CHANGED", count: ($origin | map(.request_id) | unique | length), evidence: ["native-agent/origin-changes.jsonl"],
               detail: {records: ($origin | length), not_comparable: ($origin | map(select(.comparable == false)) | length),
                        paths: ($origin | map((.paths // [])[] | .path) | unique | .[0:50]), corrupt_records: bad("native_origin")},
               candidate_cause: "다른 피처의 finalize·사용자 편집 또는 native Agent 의 원본 직접 수정(구별하지 않는다 — 경로를 확인한다)"}),
          (($hist | map(select(.reason=="REVIEW_OUTPUT_INVALID")) | length) as $n | select($n > 0)
            | {type: "REVIEW_OUTPUT_INVALID", count: $n, evidence: ["reviews/invalid-review.json"], candidate_cause: "리뷰어 출력 계약 또는 검사기 문제"}),
          (select(($need_user | length) > 0) | {type: "USER_INTERVENTION", count: ($need_user | map(.count) | add), by_reason: $need_user, evidence: ["run-state.json#history"], candidate_cause: null})
        ] | map(. + {root_cause: "UNKNOWN", confirmed: false})),
        rule_candidates: ([
          # ① 같은 규칙 id 가 서로 다른 검사 실행에서 반복
          [$signatures | group_by([.source, .rule])[] | select((map([.unit_id, .seq]) | unique | length) > 1)
            | (map([.unit_id, .seq]) | unique | length) as $n | .[0] as $f
            | {observed_error: "\($f.source) 규칙 \($f.rule) 위반",
               repetition_evidence: {basis: "같은 규칙 id 가 서로 다른 검사 실행 \($n)회의 진단에 나옴", occurrences: $n},
               related: (map(.log) | unique)}
              + (if $f.source == "fast_check" then {recommended_type: "STATIC_CHECK", automatable: "yes — 이미 결정론적 검사로 검출된다. Unit 단계(UNIT_CHECK_CMD)로 앞당길 수 있는지 검토", false_positive_risk: "low — 기존 규칙의 실행 시점만 바뀐다"}
                 elif $f.source == "unit_check" then {recommended_type: "CODEBASE_CONSTRAINT", automatable: "unknown — 구조로 위반 자체를 만들 수 없게 할 수 있는지는 사람이 판단(불가능하면 지금의 정적 검사 유지)", false_positive_risk: "unknown"}
                 else {recommended_type: "RUNTIME_TEST", automatable: "unknown — unit targeted test·TEST_CMD 로 앞당길 수 있는지 검토", false_positive_risk: "unknown"} end)],
          # ② 리뷰어가 같은 근거(basis_refs[0])로 서로 다른 issue 를 냄
          [$issues | map(select(.origin=="ROUND_1" and (.basis_refs | length) > 0)) | group_by([.category, .basis_refs[0]])[]
            | select((map([.attempt, .id]) | unique | length) > 1) | .[0] as $f
            | {observed_error: "리뷰 issue \($f.category) — 근거 \($f.basis_refs[0])",
               repetition_evidence: {basis: "같은 category·같은 근거로 서로 다른 issue \(map([.attempt, .id]) | unique | length)건", occurrences: (map([.attempt, .id]) | unique | length)},
               related: (map("\(.file)#\(.id)") | unique)}
              + (if ($f.basis_refs[0] | startswith("source:conventions.md:")) then {recommended_type: "STATIC_CHECK", automatable: "unknown — 그 컨벤션 규칙이 기계적으로 판정 가능한지 사람이 확인", false_positive_risk: "unknown"}
                 else {recommended_type: "LLM_REVIEW_REQUIRED", automatable: "no — 합의 문서 기준의 판정", false_positive_risk: "n/a"} end)],
          # ③ 같은 issue 가 수정 뒤에도 남음
          [$issues | map(select(.origin=="UNRESOLVED_PREVIOUS")) | group_by([.attempt, .id])[] | .[0] as $f
            | {observed_error: "리뷰 issue \($f.id)(\($f.category))가 수정 뒤에도 해결되지 않음",
               repetition_evidence: {basis: "리뷰어가 같은 issue id 를 UNRESOLVED_PREVIOUS 로 다시 보고", occurrences: (length + 1)},
               related: (map("\(.file)#\(.id)") | unique),
               recommended_type: "NEEDS_HUMAN_ANALYSIS", automatable: "unknown", false_positive_risk: "unknown"}]
        ] | add | map(. + {auto_promote: false, cross_feature_repetition: "unverified — 이 Feature 의 기록만 사용했다"}))
      }' > "$POST_RUN_REPORT.tmp" || return 1
  mv "$POST_RUN_REPORT.tmp" "$POST_RUN_REPORT" || return 1
  printf '사후 분석 보고서: %s — %s — 실패 유형 %s종, 규칙 개선 후보 %s건(자동 승격·자동 수정 없음 — 개선은 사용자가 고른 별도 작업으로)%s' "$POST_RUN_REPORT" \
    "$(jq -r '.outcome.summary' "$POST_RUN_REPORT")" "$(jq '.failure_analysis | length' "$POST_RUN_REPORT")" "$(jq '.rule_candidates | length' "$POST_RUN_REPORT")" \
    "$(jq -r 'if .record_integrity.complete then "" else " — [주의] 읽을 수 없는 실행 기록 \(.record_integrity.corrupt | map(.corrupt_lines) | add)줄: 집계가 완전하지 않다(record_integrity)" end' "$POST_RUN_REPORT")"
}
