#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/cost-budget.sh
# 비용 예산 admission — 러너가 통제하는 다음 '새' 유료 호출 직전에만 예산을 본다(모델·훅·네트워크 호출 없음).
# scripts/lib/bootstrap.sh 가 parent-usage.sh 뒤에 source 한다. 단독 도구(scripts/cost-budget.sh — PreToolUse 재검사)는 lib/telemetry.sh·lib/parent-usage.sh·lib/usage-collect.sh·lib/explore-usage.sh 와 함께 직접 source 한다 —
# 함수·변수 정의뿐이다. 설정은 config.sh 의 FEATURE_MAX_COST_USD · FEATURE_WARN_COST_USD · ROLE_MAX_COST_USD · ROLE_WARN_COST_USD · COST_BUDGET_UNOBSERVED_POLICY(없으면 빈 값·warn).
# 호출 지점은 네 곳뿐이다: router 의 legacy CLI 분기(invocation id 발행 직전) 두 곳, native_role_call 의 요청 없음 분기(native_prepare 직전), codex_app_begin 의 새 turn 직전.
#   결과 소비·검사·체크포인트·진단·finalize 경로에서는 부르지 않는다. 예산 초과로 모델·effort 를 바꾸거나 세션을 새로 열거나 재전송·원복하지 않는다.
# 지출 = usage_collect 뒤 usage_summary 의 feature_total.confirmed_cost_usd(자식 + 부모 귀속 + Explore 귀속, 요청마다 한 번). 누적이라 재개·새 리뷰 attempt·워커 세대 교체로 줄지 않는다.
#   공유·창 안 미귀속·추정 불가 행·미관측 세션은 옆에 따로 보고하고 0 달러로 세지 않는다. 역할 지출은 그 역할의 자식 행뿐이다.
# 멈춤: 최상위 러너(stop_need_user 정의됨)는 NEED_USER COST_BUDGET_EXCEEDED|COST_BUDGET_UNOBSERVED(exit 2), 하위 루프는 <WORK_DIR>/cost-budget-stop.json 을 쓰고 exit 44
#   (feature-run.sh native_propagate_rc 가 같은 stop_need_user 로 올린다). 형식이 틀린 설정은 같은 경로의 ENV_ERROR 다.
# =============================================================
COST_BUDGET_ROLES="DESIGNER VALIDATOR WORKER REVIEWER FIXER"
COST_BUDGET_STOP_EXIT=44

_cost_budget_set() { [ -n "${FEATURE_MAX_COST_USD:-}${FEATURE_WARN_COST_USD:-}${ROLE_MAX_COST_USD:-}${ROLE_WARN_COST_USD:-}" ]; }

# 설정 → {feature_max, feature_warn, role_max:{ROLE:USD}, role_warn:{ROLE:USD}} (stdout). 형식 오류면 사유를 stdout 에 내고 1.
_cost_budget_limits() {
  local amt='^[0-9]+(\.[0-9]+)?$' name v pair r a obj fm fw rmax='{}' rwarn='{}'
  for name in FEATURE_MAX_COST_USD FEATURE_WARN_COST_USD; do
    v="${!name:-}"
    [ -z "$v" ] || [[ "$v" =~ $amt ]] || { echo "config.sh $name='$v' — 0 이상의 USD 금액(예: 12.5)이어야 한다"; return 1; }
  done
  for name in ROLE_MAX_COST_USD ROLE_WARN_COST_USD; do
    obj='{}'
    for pair in ${!name:-}; do
      r="${pair%%=*}"; a="${pair#*=}"
      [ "$r" != "$pair" ] && [[ " $COST_BUDGET_ROLES " == *" $r "* ]] && [[ "$a" =~ $amt ]] \
        || { echo "config.sh $name 의 '$pair' — ROLE=USD 쌍이어야 한다(ROLE: $COST_BUDGET_ROLES, USD: 0 이상의 금액)"; return 1; }
      obj="$(jq -c --arg r "$r" --arg a "$a" '.[$r] = ($a | tonumber)' <<< "$obj")" || return 1
    done
    if [ "$name" = ROLE_MAX_COST_USD ]; then rmax="$obj"; else rwarn="$obj"; fi
  done
  case "${COST_BUDGET_UNOBSERVED_POLICY:-warn}" in
    warn|stop) ;;
    *) echo "config.sh COST_BUDGET_UNOBSERVED_POLICY='${COST_BUDGET_UNOBSERVED_POLICY}' — warn 또는 stop 이어야 한다"; return 1 ;;
  esac
  fm="${FEATURE_MAX_COST_USD:-}"; fw="${FEATURE_WARN_COST_USD:-}"
  jq -nc --arg fm "$fm" --arg fw "$fw" --argjson rm "$rmax" --argjson rw "$rwarn" \
    '{feature_max: (if $fm == "" then null else ($fm | tonumber) end), feature_warn: (if $fw == "" then null else ($fw | tonumber) end), role_max: $rm, role_warn: $rw}'
}

# cost_budget_spend <work_dir> [role] → JSON {scope, child, parent_attributed, explore_attributed, shared, explore_shared, unattributed, unknown_rows, unobserved_sessions, parent_incomplete_sessions, parent_incomplete[], parent_unavailable, parent_unobserved, total_known}
#   role 이 없으면 피처 지출(usage_collect 를 먼저 한 번 부른 뒤 usage_summary 의 feature_total), 있으면 그 역할의 자식 행만(부모·Explore 항목은 null).
#   usage.jsonl 의 읽을 수 없는 줄은 추정 불가 행으로 센다. 부모 수집·요약 실패는 parent_unavailable, 귀속 가능한 부모 요청이 없는 부모 요약은 parent_unobserved(둘 다 미관측)이다 — 0 달러로 세지 않는다.
#   과거 관측(원장 행)과 이번 관측의 완전성은 따로 본다: unobserved_sessions 는 원장에 행이 한 번도 없는 결속 세션, parent_incomplete 는 원장에 행이 있어도
#   이번 수집이 그 세션을 온전히 읽지 못한 세션(parent_usage_collect 의 sessions[].incomplete)이다 — 그 뒤의 지출은 원장에 없을 수 있다.
#   unknown_rows = 자식의 추정 불가·읽을 수 없는 행 + 부모의 추정 불가 요청·보조 호출(귀속·공유·창 안 미귀속) + Explore 의 추정 불가 요청(귀속·공유). 미귀속 Explore 는 이 피처의 증거가 없어 세지 않는다.
cost_budget_spend() {
  local wd="$1" role="${2:-}" child fid p s="" tmp coll=""
  # 피처 지출은 원장을 읽기 전에 수집한다 — 재관측이 자식 행(usage.jsonl)도 보정한다
  if [ -z "$role" ]; then coll="$(usage_collect "${PROJECT_ROOT:-$PWD}" "$wd" 2>/dev/null | jq -c '.parent | select(.failed | not)')" || coll=""; fi
  child="$( { [ ! -f "$wd/usage.jsonl" ] || cat "$wd/usage.jsonl"; } | jq -nRc --arg role "$role" "$USAGE_JQ_DEFS"'
    [inputs | select(test("\\S")) | (fromjson? // "__bad__")] as $all
    | ($all | map(select(type != "object")) | length) as $bad
    | ($all | map(objects) | usage_dedup | map(select($role == "" or .role == $role))) as $rows
    | {known: ($rows | map((.cost_usd // 0) + (.estimated_cost_usd // 0)) | add // 0),
       unknown: (($rows | map(select(usage_cost_unknown)) | length) + $bad)}')" || return 1
  if [ -n "$role" ]; then
    jq -nc --arg role "$role" --argjson c "$child" \
      '{scope: ("role:" + $role), child: $c.known, parent_attributed: null, explore_attributed: null, shared: null, explore_shared: null, unattributed: null,
        unknown_rows: $c.unknown, unobserved_sessions: null, parent_incomplete_sessions: null, parent_incomplete: [], parent_unavailable: false, parent_unobserved: false, total_known: $c.known}'
    return
  fi
  tmp="$(mktemp "${TMPDIR:-/tmp}/cost-budget.XXXXXX")" || return 1
  { [ ! -f "$wd/usage.jsonl" ] || cat "$wd/usage.jsonl"; } | jq -cR 'fromjson? | objects' > "$tmp" && s="$(usage_summary "$tmp" "$wd")" || s=""
  rm -f "$tmp"
  [ -n "$s" ] || return 1
  # 결속 세션의 미관측은 셀 행이 하나도 없어 요약이 {} 일 때도 알려야 하므로 부모 요약에서 읽는다
  fid="$(jq -r '.feature // empty' "$wd/feature.json" 2>/dev/null || true)"; [ -n "$fid" ] || fid="${FEATURE_ID:-}"
  p="$(parent_usage_summary "$wd" "$fid" 2>/dev/null | jq -c '{unobserved: [(.unobserved_sessions // [])[].session_id], observed: (.main_orchestrator != null)}')" || p=""
  # 요약·수집 결과는 세션·지표가 많으면 커진다 — 인자(--argjson)가 아니라 stdin 으로 넘긴다
  printf '%s\n' "$s" "${p:-null}" "${coll:-null}" | jq -nc --argjson c "$child" '
    def est($b): ($b.total_estimated_cost_usd // $b.estimated_cost_usd // 0);
    def unk($b): ($b.cost_unknown_requests_including_auxiliary // (($b.cost_unknown_requests // 0) + ($b.auxiliary.cost_unknown_iterations // 0)));
    input as $s | input as $p | input as $coll
    | (if $p.observed then $s.main_orchestrator else null end) as $m
    | ($p == null or $coll == null) as $unavailable
    | [($coll.sessions // [])[] | select(.session_id as $id | $p.unobserved // [] | index($id) | not)
       | {session_id, reasons: .incomplete}
       | select((.reasons | length) > 0)] as $inc
    | {scope: "feature", child: $c.known, parent_attributed: ($s.feature_total.parent_confirmed_cost_usd // 0), explore_attributed: ($s.feature_total.explore_confirmed_cost_usd // 0),
       shared: (if $m == null then null else est($m.shared) end), explore_shared: ($s.explore.shared.confirmed_cost_usd // 0), unattributed: (if $m == null then null else est($m.unattributed_in_window) end),
       unknown_rows: ($c.unknown + (if $m == null then 0 else unk($m.attributed) + unk($m.shared) + unk($m.unattributed_in_window) end)
         + ($s.explore.attributed.cost_unknown_requests // 0) + ($s.explore.shared.cost_unknown_requests // 0)),
       unobserved_sessions: (if $unavailable then null else ($p.unobserved | length) end),
       parent_incomplete_sessions: (if $unavailable then null else ($inc | length) end), parent_incomplete: $inc,
       parent_unavailable: $unavailable, parent_unobserved: ($unavailable == false and $m == null), total_known: ($s.feature_total.confirmed_cost_usd // $c.known)}'
}

# limits policy role model effort label work_dir → {code: ADMIT|COST_BUDGET_EXCEEDED|COST_BUDGET_UNOBSERVED, warnings[], detail}
#   판정 순서: 최대 도달 → 비용을 모르는 부분(policy stop 이면 멈춤, warn 이면 경고) → 경고 수준. 이 예산이 걸리지 않는 역할·피처면 지출을 읽지 않고 ADMIT.
#   러너의 멈춤과 PreToolUse 재검사의 거부가 같은 detail 을 쓴다.
_cost_budget_evaluate() {
  local limits="$1" policy="$2" role="$3" model="$4" effort="$5" label="$6" wd="$7" fs='null' rs='null'
  if jq -e '.feature_max != null or .feature_warn != null' <<< "$limits" >/dev/null; then fs="$(cost_budget_spend "$wd")" || fs='null'; fi
  if jq -e --arg r "$role" '.role_max[$r] != null or .role_warn[$r] != null' <<< "$limits" >/dev/null; then rs="$(cost_budget_spend "$wd" "$role")" || rs='null'; fi
  jq -nc --argjson l "$limits" --arg policy "$policy" --arg role "$role" --arg model "$model" --arg effort "$effort" --arg label "$label" --argjson fs "$fs" --argjson rs "$rs" '
    def usd: if . == null then "미관측" else "$" + (. * 10000 | round / 10000 | tostring) end;
    ($l.feature_max != null or $l.feature_warn != null) as $fa
    | ($l.role_max[$role] != null or $l.role_warn[$role] != null) as $ra
    | ($fa and $fs == null) as $f_fail | ($ra and $rs == null) as $r_fail
    | ([if $fa and ($fs != null) and $l.feature_max != null and $fs.total_known >= $l.feature_max then "FEATURE_MAX_COST_USD=\($l.feature_max)" else empty end,
        if $ra and ($rs != null) and $l.role_max[$role] != null and $rs.total_known >= $l.role_max[$role] then "ROLE_MAX_COST_USD \($role)=\($l.role_max[$role])" else empty end]) as $over
    | ((if $fa and $fs != null then $fs.unknown_rows + ($fs.unobserved_sessions // 0) + ($fs.parent_incomplete_sessions // 0) + (if $fs.parent_unavailable or $fs.parent_unobserved then 1 else 0 end) else 0 end)
       + (if $ra and $rs != null then $rs.unknown_rows else 0 end) + (if $f_fail or $r_fail then 1 else 0 end)) as $unk
    | ([if $fa and $fs != null and $l.feature_warn != null and $fs.total_known >= $l.feature_warn then "피처 지출 \($fs.total_known | usd) ≥ FEATURE_WARN_COST_USD=\($l.feature_warn)" else empty end,
        if $ra and $rs != null and $l.role_warn[$role] != null and $rs.total_known >= $l.role_warn[$role] then "\($role) 지출 \($rs.total_known | usd) ≥ ROLE_WARN_COST_USD \($role)=\($l.role_warn[$role])" else empty end]) as $warn_lv
    | (if ($over | length) > 0 then "COST_BUDGET_EXCEEDED" elif $unk > 0 and $policy == "stop" then "COST_BUDGET_UNOBSERVED" else "ADMIT" end) as $code
    | ([if $fa then (if $fs == null then "피처: 지출 계산 실패(미관측)"
                     else "피처 확정 추정 \($fs.total_known | usd) = 자식 \($fs.child | usd) + 부모 귀속 \($fs.parent_attributed | usd) + Explore 귀속 \($fs.explore_attributed | usd) / 옆에 따로: 부모 공유 \($fs.shared | usd) · Explore 공유 \($fs.explore_shared | usd) · 창 안 미귀속 \($fs.unattributed | usd) · 추정 불가 행 \($fs.unknown_rows)건 · 미관측 세션 \($fs.unobserved_sessions // "?")개\(if ($fs.parent_incomplete_sessions // 0) > 0 then " · 이번 관측이 불완전한 부모 세션 \($fs.parent_incomplete_sessions)개(\([$fs.parent_incomplete[] | .session_id + ": " + (.reasons | join(", "))] | join("; ")))" else "" end)\(if $fs.parent_unavailable then " · 부모 원장 수집·요약 실패(미관측)" elif $fs.parent_unobserved then " · 이 피처에 귀속되는 부모 요청 없음(미관측 — 0 달러 아님)" else "" end)" end) else empty end,
        if $ra then (if $rs == null then "\($role): 지출 계산 실패(미관측)" else "\($role) 자식 호출 \($rs.total_known | usd)(추정 불가 행 \($rs.unknown_rows)건)" end) else empty end] | join(" / ")) as $spend
    | ([if $l.feature_max != null then "FEATURE_MAX_COST_USD=\($l.feature_max)" else empty end, if $l.feature_warn != null then "FEATURE_WARN_COST_USD=\($l.feature_warn)" else empty end,
        if $l.role_max[$role] != null then "ROLE_MAX_COST_USD \($role)=\($l.role_max[$role])" else empty end, if $l.role_warn[$role] != null then "ROLE_WARN_COST_USD \($role)=\($l.role_warn[$role])" else empty end,
        "COST_BUDGET_UNOBSERVED_POLICY=\($policy)"] | join(", ")) as $budget
    | {code: $code,
       warnings: ($warn_lv + (if $unk > 0 and $code == "ADMIT" then ["비용을 모르는 부분이 있다(추정 불가 행·미관측 세션·불완전 관측 세션·계산 실패 \($unk)건 — 0 달러로 세지 않음). COST_BUDGET_UNOBSERVED_POLICY=warn 이라 진행한다 — \($spend)"] else [] end)),
       detail: ((if $code == "COST_BUDGET_EXCEEDED" then "비용 예산 도달(\($over | join(", ")))"
                 else "비용을 모르는 부분이 있어 멈춘다(추정 불가 행·미관측 세션·불완전 관측 세션·계산 실패 \($unk)건 — 0 달러로 세지 않음, COST_BUDGET_UNOBSERVED_POLICY=stop)" end)
                + " — 새 유료 호출을 시작하지 않았다(기존 상태·결과·누적 지출 보존). 지출(USD, API 표준 요금 환산 추정 — 실제 청구액 아님): \($spend). 예산: \($budget). 다음 호출: role \($role) / model \($model) / effort \($effort) / label \($label)."
                + " 선택: config.sh 의 예산(또는 정책)을 올리고 같은 명령을 재실행하거나, 여기서 멈춘다(모델·effort 자동 변경·새 세션·재전송·원복 없음)."
                + " 이 예산은 러너가 통제하는 호출 경계의 admission control 이다 — 이미 진행 중인 자식 요청과 부모 세션 요청은 예산을 넘을 수 있다.")}'
}

# 멈춤: status(NEED_USER|ENV_ERROR) reason detail — 반환하지 않는다
_cost_budget_stop() {
  if declare -F stop_need_user >/dev/null; then
    [ "$1" != ENV_ERROR ] || env_error "$3"
    stop_need_user "$2" "$3"
  fi
  jq -n --arg s "$1" --arg r "$2" --arg d "$3" --arg now "$(date '+%FT%T%z')" '{status: $s, reason: $r, detail: $d, at: $now}' > "$WORK_DIR/cost-budget-stop.json" \
    || echo "[WARN] cost-budget-stop.json 기록 실패 — 상위 러너는 사유를 읽지 못한다" >&2
  echo "[STOP] $2: $3" >&2
  exit "$COST_BUDGET_STOP_EXIT"
}

# cost_budget_admit <role> <model> <effort> <label> → 0(진행) | 멈춤. 예산 금액이 하나도 없고 정책 값이 올바르면 아무것도 읽지 않고 0(정책 값이 틀리면 금액이 없어도 ENV_ERROR).
cost_budget_admit() {
  local role="$1" model="$2" effort="$3" label="$4" limits dec code w
  if ! _cost_budget_set; then
    case "${COST_BUDGET_UNOBSERVED_POLICY:-warn}" in warn|stop) return 0;; esac
  fi
  limits="$(_cost_budget_limits)" || _cost_budget_stop ENV_ERROR ENV_ERROR "비용 예산 설정 오류(유료 호출 전): $limits"
  dec="$(_cost_budget_evaluate "$limits" "${COST_BUDGET_UNOBSERVED_POLICY:-warn}" "$role" "$model" "$effort" "$label" "$WORK_DIR")" \
    || _cost_budget_stop ENV_ERROR ENV_ERROR "비용 예산 판정을 실행하지 못했다(jq) — 유료 호출 전에 멈춘다"
  while IFS= read -r w; do [ -z "$w" ] || echo "[WARN] COST_BUDGET($role / $label): $w" >&2; done < <(jq -r '.warnings[]' <<< "$dec")
  code="$(jq -r '.code' <<< "$dec")"
  [ "$code" != ADMIT ] || return 0
  _cost_budget_stop NEED_USER "$code" "$(jq -r '.detail' <<< "$dec")"
}

# cost_budget_validate → 0 | ENV_ERROR 멈춤. 예산 설정 형식만 검사한다(지출을 읽지 않는다 — admission 이 아니다). PREPARED 요청을 다시 안내할 때 틀린 설정이 예산 필드와 함께 사라지지 않게 한다.
cost_budget_validate() {
  local out
  out="$(_cost_budget_limits)" || _cost_budget_stop ENV_ERROR ENV_ERROR "비용 예산 설정 오류(유료 호출 전): $out"
}

# native_prepare 가 요청에 싣는 값: {limits, policy} — 예산이 없으면 null(요청에 싣지 않는다). PreToolUse 재검사가 이 값으로 다시 판정한다.
cost_budget_request_json() {
  local limits
  _cost_budget_set || { echo null; return 0; }
  limits="$(_cost_budget_limits)" || return 1
  jq -nc --argjson l "$limits" --arg p "${COST_BUDGET_UNOBSERVED_POLICY:-warn}" '{limits: $l, policy: $p}'
}
