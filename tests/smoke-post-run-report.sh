#!/usr/bin/env bash
# =============================================================
# 스모크: DONE 뒤 사후 분석 보고서(post-run-report.json)
# 실제 LLM 호출 없음 (공용 mock CLI: 역할은 스키마로 판별, 모델→CLI 매핑 무관), 임시 fixture 프로젝트
# 파일 경로: tests/smoke-post-run-report.sh
# 사용법: bash tests/smoke-post-run-report.sh   (어디서든 실행 가능)
#
# 공용 준비(fixture 프로젝트·mock·도우미): tests/verification-gates-fixture.sh
# DONE 뒤 분석:
#   D1~D12. 보고서 생성 · usage 집계와 숫자 일치 · reported/estimated 구분 · 미관측 ≠ 0 · 실패 없으면 RCA 없음 · 반복 오류 후보에 근거 · 근거 없으면 후보 없음 ·
#           재생성해도 같은 내용 · 생성 실패해도 DONE · 프로덕션 파일·승인 지문 불변 · DONE 재실행 = 모델·검증 명령 0회 · 완료 알림 중복 없음
#   D13. 손상된 실행 기록(JSONL)은 조용히 빠지지 않는다 — record_integrity 와 해당 집계의 corrupt_records 로 드러난다(미관측과 구분)
#   D14. usage.jsonl 이 손상돼도 보고서는 생성된다 — 읽힌 줄만의 하한값임을 밝히고(unreadable_usage_records·totals_are_lower_bound), 빠진 줄을 0 달러로 세지 않는다
#   D15. native 요청 중 원본 저장소 변경 경고(native-agent/origin-changes.jsonl)는 failure_analysis 의 NATIVE_ORIGIN_CHANGED 로 집계된다
#   D16. 부모 오케스트레이터 원장(parent-usage.jsonl) 없음 → main_orchestrator·기존 cost_summary 값 불변 + parent·optimization_settings·role_prompt_delivery / 있음 → 부모 블록, 자식 합계 불변
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/verification-gates-fixture.sh"

# ===================== DONE 뒤 사후 분석 =====================
# 실패 이력이 있는 실행: unit 01·02 가 같은 규칙을 위반(서로 다른 검사 실행 2회) + 위험도 검증 위반 1회 + usage 미관측 행 1건
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; set_cfg RISK_VERIFY_CMD "tools/risk.sh"; rmode auto
flag worker-bad-01; flag worker-bad-02; flag worker-risky
: > "$MOCK_LOG"
NTFY_TOPIC=smoke-topic NTFY_CURL_BIN="$TMP/bin/curl-mock" bash "$RUN" > "$TMP/run.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D: DONE 기대(exit $rc, $(status)/$(reason))"
[ "$(calls ntfy)" -eq 1 ] || fail "D12: 완료 알림이 1회가 아님: $(calls ntfy)"
REPORT=.agent-work/post-run-report.json
[ -f "$REPORT" ] || fail "D1: DONE 뒤 보고서가 없음"
jq -e --arg fp "$(cat .agent-work/approved.fingerprint)" '.version==4 and .status=="DONE" and .source_fingerprint==$fp and (.generated_at|type)=="string"
  and .outcome.review_status=="APPROVED" and .outcome.user_acceptance=="NOT_APPLICABLE" and .source_acceptance=="ABSENT"
  and .outcome.product_acceptance.status=="NOT_REQUIRED" and (.outcome.product_acceptance.accepted|not) and (.source_product_acceptance|type)=="string"
  and (.cost_summary|type)=="object" and (.verification_summary|type)=="object" and (.failure_analysis|type)=="array" and (.rule_candidates|type)=="array"' "$REPORT" >/dev/null \
  || fail "D1: 보고서 구조 불일치: $(jq -c 'keys' "$REPORT")"
grep -q '사후 분석 보고서: .agent-work/post-run-report.json' "$TMP/run.log" || fail "D1: 로그에 보고서 경로가 없음"
view="$SKILL_SRC/scripts/lib/done-summary.jq"
jq -ce -f "$view" "$REPORT" > "$TMP/view.json" || fail "D1: 보고용 필드 추출 실패"
jq -e --slurpfile full "$REPORT" '
  . as $v | $full[0] as $f
  | all(keys[]; . as $k | $k == "cost_summary" or $v[$k] == $f[$k])
    and all(["observed","main_orchestrator","totals_are_lower_bound","reviewer","fixer","worker_fix_turns"][];
            . as $k | ($v.cost_summary | has($k)) and $v.cost_summary[$k] == $f.cost_summary[$k])
    and (.cost_summary | has("role_prompt_delivery") | not)' "$TMP/view.json" >/dev/null || fail "D1: 보고용 필드 불일치"
jq '.status="USER_ACCEPTED_UNAPPROVED"' "$REPORT" | jq -ce -f "$view" >/dev/null 2>&1 && fail "D1: 미승인 결과를 DONE 으로 읽음"
# D2/D3: 기존 usage 집계(usage-summary.json = usage_summary)와 같은 숫자, reported / estimated 분리
jq -e --slurpfile s .agent-work/usage-summary.json '.cost_summary.observed as $o | $s[0] as $u
  | $o.invocations==$u.invocations and $o.reported_cost_usd==$u.reported_cost_usd and $o.estimated_cost_usd==$u.estimated_cost_usd
    and $o.combined_cost_usd_estimate==$u.combined_cost_usd_estimate and $o.cost_unknown_invocations==$u.cost_unknown_invocations
    and .cost_summary.by_role.WORKER.reported_cost_usd==$u.by_role.WORKER.reported_cost_usd and .cost_summary.by_role.REVIEWER.estimated_cost_usd==$u.by_role.REVIEWER.estimated_cost_usd' "$REPORT" >/dev/null \
  || fail "D2: 보고서 비용이 usage-summary.json 과 다름: $(jq -c '.cost_summary.observed' "$REPORT") vs $(jq -c '{invocations, reported_cost_usd, estimated_cost_usd}' .agent-work/usage-summary.json)"
# 자식 호출 범위·메인 미관측·중복 묶음·실패·가격 가정·backend 별 num_turns 는 usage_summary 값을 그대로 옮긴다(native 행이 없으면 수용 분류는 모두 0)
jq -e --slurpfile s .agent-work/usage-summary.json '.cost_summary as $c | $s[0] as $u
  | $c.scope == "child_invocations" and $c.main_orchestrator.status == "unobserved" and $c.duplicate_usage_rows == $u.duplicate_usage_rows
    and $c.failed_invocations == $u.failed_invocations and $c.pricing_assumptions == $u.pricing_assumptions and $c.num_turns_by_backend == $u.num_turns_by_backend
    and ($c.num_turns_by_backend | length) > 0 and ($c.native_acceptance | .accepted == 0 and .rejected == 0 and .rejected_unbound_requests.requests == 0)' "$REPORT" >/dev/null \
  || fail "D2: 보고서의 범위·중복·실패·backend 별 num_turns 가 usage-summary.json 과 다름: $(jq -c '.cost_summary | {scope, duplicate_usage_rows, failed_invocations, num_turns_by_backend, native_acceptance}' "$REPORT")"
jq -e '.cost_summary.observed.reported_cost_usd > 0 and .cost_summary.observed.estimated_cost_usd > 0 and .cost_summary.by_role.REVIEWER.reported_cost_usd == 0
  and .cost_summary.by_role.WORKER.estimated_cost_usd == 0 and (.cost_summary.cost_note | test("추정"))' "$REPORT" >/dev/null || fail "D3: 보고 비용과 추정 비용이 구분되지 않음: $(jq -c '.cost_summary.by_role' "$REPORT")"
jq -e '.cost_summary.worker_fix_turns.unit_fix.invocations==2 and .cost_summary.worker_fix_turns.verify_fix.invocations==1 and .cost_summary.worker_fix_turns.total.invocations==3
  and .cost_summary.reviewer.invocations==2 and .cost_summary.reviewer.re_invocations==1 and .cost_summary.counterfactual_savings.usd==null and .cost_summary.counterfactual_savings.status=="unknown"
  and .cost_summary.counterfactual_savings.blocked_before_llm_review.unit_check_violations==2 and .cost_summary.model_invocations_total==(.cost_summary.observed.invocations)' "$REPORT" >/dev/null \
  || fail "D: 수정 턴·리뷰어 재호출 집계 또는 반사실적 절감(unknown) 표기가 다름: $(jq -c '.cost_summary | {worker_fix_turns, reviewer, counterfactual_savings}' "$REPORT")"
# unit 검사 5회 = unit 마다 위반 1 + 통과 1, 그리고 위험도 검증의 worker-fix 가 unit 01 의 코드(src/a.txt)를 고친 뒤 리뷰 전에 돈 01 재검증 1회(U11)
case "$(seq_all)" in *"|reviewer|risk|risk-fix|ucheck:01|reviewer|risk|risk-extra|full-test|"*) ;; *) false;; esac \
  || fail "D: 위험도 수정 턴 뒤·재리뷰 전에 unit 01 재검증이 없음: $(seq_all)"
jq -e '.verification_summary.unit.unit_check | .configured and .runs==5 and .violation==2 and .pass==3 and .corrupt_records==0' "$REPORT" >/dev/null || fail "D: unit 검사 집계 불일치: $(jq -c '.verification_summary.unit.unit_check' "$REPORT")"
jq -e '.record_integrity.complete==true and .record_integrity.corrupt==[]' "$REPORT" >/dev/null || fail "D13: 온전한 기록인데 record_integrity 가 complete 가 아님: $(jq -c '.record_integrity' "$REPORT")"
jq -e '.verification_summary.unit.targeted_test | .observed and .runs==4 and .failures==0' "$REPORT" >/dev/null || fail "D: targeted test 집계 불일치: $(jq -c '.verification_summary.unit.targeted_test' "$REPORT")"
jq -e '.verification_summary.feature | .risk_verify.runs==2 and .risk_verify.violation==1 and .risk_verify.last.risk_level=="HIGH" and .final_verify.observed and .final_verify.runs==1 and .final_verify.failures==0
  and .review.reviewer_outputs==2 and .fast_check.configured==false' "$REPORT" >/dev/null || fail "D: feature 단계 검증 집계 불일치: $(jq -c '.verification_summary.feature' "$REPORT")"
# D6: 반복 오류 후보에는 실제 근거가 붙고 자동 승격은 없다
jq -e '(.rule_candidates | length)==1 and (.rule_candidates[0] | .recommended_type=="CODEBASE_CONSTRAINT" and .auto_promote==false and (.observed_error | test("no-bad-token"))
  and .repetition_evidence.occurrences==2 and (.related | length)==2 and (.cross_feature_repetition | test("unverified")) and (.automatable|type)=="string" and (.false_positive_risk|type)=="string")' "$REPORT" >/dev/null \
  || fail "D6: 반복 오류 후보·근거가 기대와 다름: $(jq -c '.rule_candidates' "$REPORT")"
for f in $(jq -r '.rule_candidates[0].related[]' "$REPORT"); do grep -q 'no-bad-token' "$f" || fail "D6: 후보의 근거 로그에 그 규칙이 없음: $f"; done
jq -e '[.failure_analysis[].type] | index("UNIT_CHECK_VIOLATION") != null and index("RISK_VERIFY_VIOLATION") != null and index("UNIT_TEST_FAILURE") == null' "$REPORT" >/dev/null \
  || fail "D: failure_analysis 가 관측된 실패만 담지 않음: $(jq -c '[.failure_analysis[].type]' "$REPORT")"
pass "D1·D2·D3·D6: DONE 뒤 보고서 생성 — 비용은 usage 집계와 일치(reported/estimated 분리, 절감액 unknown), 반복 오류 후보에 근거 로그·자동 승격 false"

# D10/D11/D12: DONE 재실행 = 모델·검증 명령·알림 0회, 프로덕션 파일·승인 지문·기록 불변
cp "$REPORT" "$TMP/report.keep"
before_state="$(git status --porcelain; cat .agent-work/approved.fingerprint; cat .agent-work/usage.jsonl .agent-work/risk-verify/history.jsonl .agent-work/units/*/unit-check/history.jsonl | shasum)"
: > "$MOCK_LOG"
NTFY_TOPIC=smoke-topic NTFY_CURL_BIN="$TMP/bin/curl-mock" bash "$RUN" > "$TMP/run.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] || fail "D11/D12: DONE 재실행이 모델·검증 명령·알림을 다시 부름(exit $rc): $(seq_all)"
cmp -s "$REPORT" "$TMP/report.keep" || fail "D8: 보고서가 있는 DONE 재실행이 보고서를 다시 씀"
# D8: 보고서가 없을 때만 모델 호출 없이 다시 만들고, 같은 입력이면 같은 내용이다(중복 집계 없음)
mv "$REPORT" "$TMP/report.moved"
: > "$MOCK_LOG"
NTFY_TOPIC=smoke-topic NTFY_CURL_BIN="$TMP/bin/curl-mock" bash "$RUN" > "$TMP/run.log" 2>&1; rc=$?
[ "$rc" -eq 0 ] && [ ! -s "$MOCK_LOG" ] && [ -f "$REPORT" ] || fail "D8: 누락된 보고서를 모델 호출 없이 다시 만들지 못함(exit $rc): $(seq_all)"
cmp -s "$REPORT" "$TMP/report.keep" || fail "D8: 다시 만든 보고서가 처음과 다름(중복 집계·비결정): $(diff <(jq -S . "$TMP/report.keep") <(jq -S . "$REPORT") | head -5)"
after_state="$(git status --porcelain; cat .agent-work/approved.fingerprint; cat .agent-work/usage.jsonl .agent-work/risk-verify/history.jsonl .agent-work/units/*/unit-check/history.jsonl | shasum)"
[ "$before_state" = "$after_state" ] && [ "$(status)" = DONE ] || fail "D10: 보고서 생성이 프로덕션 파일·승인 지문·기존 기록을 바꿈"
pass "D8·D10·D11·D12: DONE 재실행은 모델·검증 명령·알림 0회 — 누락된 보고서만 같은 내용으로 재생성, 코드·승인 지문·기록 불변"

# D4: 미관측 비용은 0 이 아니다
reset_tree; flag claude-no-usage
rc="$(run_runner)"
[ "$rc" -eq 0 ] || fail "D4: DONE 기대(exit $rc, $(reason))"
jq -e --slurpfile s .agent-work/usage-summary.json '.cost_summary.observed.cost_unknown_invocations > 0 and .cost_summary.observed.cost_unknown_invocations==$s[0].cost_unknown_invocations
  and .cost_summary.by_role.WORKER.cost_unknown_invocations==2 and .cost_summary.by_role.WORKER.reported_cost_usd==0' "$REPORT" >/dev/null \
  || fail "D4: 미관측 비용 호출 수가 보고서에 없음: $(jq -c '.cost_summary | {observed, worker:.by_role.WORKER}' "$REPORT")"
pass "D4: 비용을 관측하지 못한 호출은 cost_unknown_invocations 로 센다(0 달러로 합산하지 않음)"

# D9: 분석 실패는 DONE 을 바꾸지 않는다
reset_tree
mkdir .agent-work/post-run-report.json.tmp   # 보고서 임시 파일을 쓸 수 없게 한다
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D9: 분석 실패가 DONE·exit 0 을 바꿈(exit $rc, $(status))"
[ ! -f "$REPORT" ] && grep -q '\[WARN\] 사후 분석 보고서 생성 실패' "$TMP/run.log" && [ -s .agent-work/post-run-report.error.log ] || fail "D9: 실패 경고·진단이 남지 않음"
grep -q '^\[.*DONE$' "$TMP/run.log" || fail "D9: DONE 로그가 없음"
rmdir .agent-work/post-run-report.json.tmp
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ -f "$REPORT" ] && [ ! -s "$MOCK_LOG" ] || fail "D9: 원인 해소 뒤 재실행이 모델 호출 없이 보고서를 만들지 못함(exit $rc): $(seq_all)"
pass "D9: 분석 실패는 경고·진단만 남기고 DONE(exit 0) 유지 — 원인 해소 뒤 재실행이 모델 호출 없이 보고서를 만든다"

# D15: native 요청 중 원본 저장소 변경 경고(native-agent/origin-changes.jsonl)는 failure_analysis 의 NATIVE_ORIGIN_CHANGED 로 집계된다(근본 원인 단정 없음, 손상 줄은 record_integrity)
mkdir -p .agent-work/native-agent
{ printf '%s\n' '{"kind":"NATIVE_ORIGIN_CHANGED","stage":"redispatch","request_id":"native-x","comparable":true,"paths":[{"status":"M","path":"o.txt"}]}' \
                '{"kind":"NATIVE_ORIGIN_CHANGED","stage":"accept","request_id":"native-x","comparable":true,"paths":[{"status":"M","path":"o.txt"},{"status":"A","path":"n.txt"}]}' \
                '{"kind":"NATIVE_ORIGIN_CHANGED","stage":"accept","request_id":"native-y","comparable":false,"reason":"r","paths":[]}' 'not json'; } > .agent-work/native-agent/origin-changes.jsonl
mv "$REPORT" "$TMP/report.d14"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ -f "$REPORT" ] && [ ! -s "$MOCK_LOG" ] || fail "D15: 보고서 재생성 실패 또는 모델 호출(exit $rc): $(seq_all)"
jq -e '[.failure_analysis[] | select(.type=="NATIVE_ORIGIN_CHANGED")] | length==1 and (.[0] | .count==2 and .detail.records==3 and .detail.not_comparable==1
  and .detail.paths==["n.txt","o.txt"] and .detail.corrupt_records==1 and .root_cause=="UNKNOWN" and .confirmed==false and .evidence==["native-agent/origin-changes.jsonl"])' "$REPORT" >/dev/null \
  || fail "D15: 원본 변경 경고 집계 불일치: $(jq -c '.failure_analysis' "$REPORT")"
jq -e '.record_integrity.complete==false and (.record_integrity.corrupt | map(select(.source=="native_origin")) | .[0].corrupt_lines)==1' "$REPORT" >/dev/null \
  || fail "D15: 손상된 원본 변경 기록이 record_integrity 에 없음: $(jq -c '.record_integrity' "$REPORT")"
rm -f .agent-work/native-agent/origin-changes.jsonl
pass "D15: native 원본 변경 경고는 NATIVE_ORIGIN_CHANGED(요청 수·기록 수·비교 불가·경로)로 집계 — 근본 원인 UNKNOWN, 손상 줄은 record_integrity"

# D13: 손상된 실행 기록은 조용히 빠지지 않는다 — 읽힌 줄만 센 집계라는 사실이 보고서에 남는다
reset_tree; set_cfg UNIT_CHECK_CMD "tools/unit-check.sh"; flag fail-test-01
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D13: DONE 기대(exit $rc, $(status)/$(reason))"
jq -e '.record_integrity.complete==true and .verification_summary.unit.targeted_test.runs==3 and .verification_summary.unit.targeted_test.failures==1' "$REPORT" >/dev/null \
  || fail "D13: 픽스처 — 온전한 기록의 집계가 다름: $(jq -c '{record_integrity, t:.verification_summary.unit.targeted_test}' "$REPORT")"
TH=.agent-work/units/01-a/targeted-test.history.jsonl
{ printf '{"unit_id":"01-a","n":1,"status":"FA\n'; sed -n '2,$p' "$TH"; } > "$TMP/th.corrupt" && cat "$TMP/th.corrupt" > "$TH"   # 실패 행이 잘린 기록(디스크 오류·중단된 쓰기 흉내)
printf 'not json at all\n' >> .agent-work/units/02-b/unit-check/history.jsonl
mv "$REPORT" "$TMP/report.intact"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ -f "$REPORT" ] && [ ! -s "$MOCK_LOG" ] || fail "D13: 보고서를 모델 호출 없이 다시 만들지 못함(exit $rc): $(seq_all)"
jq -e --arg th "$TH" '.record_integrity.complete==false and (.record_integrity.corrupt | length)==2
  and (.record_integrity.corrupt | map(select(.source=="targeted_test" and (.file | endswith($th)) and .corrupt_lines==1)) | length)==1
  and (.record_integrity.corrupt | map(select(.source=="unit_check" and .corrupt_lines==1)) | length)==1
  and .verification_summary.unit.targeted_test.corrupt_records==1 and .verification_summary.unit.targeted_test.runs==2 and .verification_summary.unit.targeted_test.failures==0
  and .verification_summary.unit.unit_check.corrupt_records==1 and .verification_summary.feature.final_verify.corrupt_records==0' "$REPORT" >/dev/null \
  || fail "D13: 손상된 기록이 보고서에 드러나지 않음: $(jq -c '{record_integrity, t:.verification_summary.unit.targeted_test, u:.verification_summary.unit.unit_check.corrupt_records}' "$REPORT")"
grep -q '읽을 수 없는 실행 기록 2줄' "$TMP/run.log" || fail "D13: 로그에 손상 기록 경고가 없음"
# 기록이 통째로 읽히지 않으면 '미관측'이 아니라 '손상'이다
printf 'garbage\n' > .agent-work/reviews/verify.history.jsonl
mv "$REPORT" "$TMP/report.partial"
rc="$(run_runner)"
jq -e '.verification_summary.feature.final_verify | .observed==false and .corrupt_records==1 and (.note | test("손상"))' "$REPORT" >/dev/null \
  || fail "D13: 전부 손상된 기록이 미관측으로 보고됨: $(jq -c '.verification_summary.feature.final_verify' "$REPORT")"
pass "D13: 손상된 JSONL 기록 — record_integrity.complete=false, 파일·줄 수와 항목별 corrupt_records 로 구분(미관측과 다름), 읽힌 줄만 센 집계임을 명시"

# D14: usage.jsonl 이 손상돼도 보고서는 생성된다 — 읽힌 줄만의 하한값임을 밝히고 빠진 줄을 0 달러로 세지 않는다
reset_tree
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D14: DONE 기대(exit $rc, $(status)/$(reason))"
jq -e '.cost_summary.unreadable_usage_records==0 and .cost_summary.totals_are_lower_bound==false and .cost_summary.corrupt_records==0' "$REPORT" >/dev/null \
  || fail "D14: 온전한 usage 기록인데 하한값으로 표시됨: $(jq -c '.cost_summary | {unreadable_usage_records, totals_are_lower_bound}' "$REPORT")"
cp "$REPORT" "$TMP/report.usage-intact"
printf '{"role":"WORKER","label":"worker-xx","cost_usd":0.\n' >> .agent-work/usage.jsonl   # 잘린 행(중단된 쓰기 흉내) — 이 호출의 비용은 읽을 수 없다
mv "$REPORT" "$TMP/report.before-usage-corrupt"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ -f "$REPORT" ] && [ ! -s "$MOCK_LOG" ] || fail "D14: 손상된 usage.jsonl 에서 보고서가 생성되지 않음(exit $rc): $(tail -3 .agent-work/post-run-report.error.log 2>/dev/null)"
jq -e --slurpfile a "$TMP/report.usage-intact" '.record_integrity.complete==false
  and (.record_integrity.corrupt | map(select(.source=="usage" and .corrupt_lines==1)) | length)==1
  and .cost_summary.unreadable_usage_records==1 and .cost_summary.totals_are_lower_bound==true and .cost_summary.corrupt_records==1
  and .cost_summary.observed==$a[0].cost_summary.observed and .cost_summary.model_invocations_total==$a[0].cost_summary.model_invocations_total
  and (.cost_summary.cost_note | test("하한값"))' "$REPORT" >/dev/null \
  || fail "D14: 손상된 usage 줄이 보고서에 드러나지 않거나 합계가 달라짐: $(jq -c '{ri:.record_integrity, c:(.cost_summary | {observed, unreadable_usage_records, totals_are_lower_bound, cost_note})}' "$REPORT")"
[ ! -e "$REPORT.usage.tmp" ] || fail "D14: 임시 사본이 남음"
# 전부 읽을 수 없으면 비용은 0 이 아니라 미관측이다
printf 'garbage one\ngarbage two\n' > .agent-work/usage.jsonl
mv "$REPORT" "$TMP/report.usage-partial"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ -f "$REPORT" ] || fail "D14: 전부 손상된 usage.jsonl 에서 보고서가 생성되지 않음(exit $rc)"
jq -e '.cost_summary.observed==null and .cost_summary.unreadable_usage_records==2 and .cost_summary.totals_are_lower_bound==true and (.cost_summary.cost_note | test("읽을 수 있는 줄이 없음"))' "$REPORT" >/dev/null \
  || fail "D14: 전부 손상된 usage 가 0 달러·기록 없음으로 보고됨: $(jq -c '.cost_summary | {observed, unreadable_usage_records, cost_note}' "$REPORT")"
pass "D14: 손상된 usage.jsonl — 보고서 생성, 읽힌 줄만의 하한값 표시(unreadable_usage_records·totals_are_lower_bound), 전부 손상이면 비용 미관측(0 달러 아님)"

# D16: 부모 오케스트레이터 블록(scripts/lib/parent-usage.sh) — 결속 세션·원장이 없으면 main_orchestrator 는 지금의 unobserved 객체 그대로이고
#      기존 cost_summary 값은 변하지 않으며 parent(미관측)·optimization_settings·role_prompt_delivery 만 더해진다.
#      원장(parent-usage.jsonl)에 이 피처의 행이 있으면 부모 블록이 채워지고 자식 합계는 그대로다(부모 비용을 자식 합계에 더하지 않는다).
#      부모 귀속 요청의 보조 비용 일부가 미관측이면 partial 이고, 확인된 보조 비용만 부모의 알려진 합계에 들어간다.
reset_tree
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D16: DONE 기대(exit $rc, $(status)/$(reason))"
[ ! -e .agent-work/parent-usage.jsonl ] && [ ! -e .agent-work/parent-sessions.jsonl ] || fail "D16: 결속 세션이 없는데 부모 원장·결속 기록이 생김"
jq -e --slurpfile s .agent-work/usage-summary.json '.cost_summary as $c | $s[0] as $u
  | $u.main_orchestrator == {status: "unobserved", reason: "대화형 메인 세션 전사는 다른 작업과 섞여 러너가 귀속할 수 없다 — 이 합계는 러너가 띄운 자식 호출만이다"}
  and $c.main_orchestrator == $u.main_orchestrator and $c.scope == "child_invocations"
  and $c.parent.status == "unobserved" and $c.combined_known_cost_usd_estimate == $c.observed.combined_cost_usd_estimate
  and $c.feature_total == $u.feature_total and $c.explore == $u.explore and $c.feature_total.confirmed_cost_usd == $c.combined_known_cost_usd_estimate
  and $c.feature_total.complete == false and ($c.feature_total.incomplete_reasons | index("parent_unobserved")) != null
  and (.optimization_settings | type) == "object" and (.optimization_settings | has("FEATURE_DELIVERY_MODE") and has("budget") and has("compaction"))
  and $c.role_prompt_delivery.WORKER.invocations == $c.by_role.WORKER.invocations and ($c.role_prompt_delivery.WORKER.prompt_bytes_total > 0)
  and ($c.role_prompt_delivery.REVIEWER | has("prompt_bytes_mean"))
  and ($c.role_prompt_delivery.WORKER | has("blocks_by_kind")) and ($c.role_prompt_delivery.REVIEWER | has("blocks_by_kind")) and ($c.tool_output | type) == "object"' "$REPORT" >/dev/null \
  || fail "D16: 원장 없는 보고서의 부모·설정·프롬프트 전달 블록 불일치: $(jq -c '.cost_summary | {main_orchestrator, parent, combined_known_cost_usd_estimate, role_prompt_delivery}' "$REPORT")"
grep -q '자식 호출 [0-9]*건 — 메인 오케스트레이터 미관측' "$TMP/run.log" || fail "D16: 원장이 없는데 비용 줄의 메인 미관측 문구가 바뀜"
cp "$REPORT" "$TMP/report.no-parent"
reset_tree
{ jq -nc --arg f "$FID" '{schema_version: 1, request_key: "sess-fixture:m1", session_id: "sess-fixture", message_id: "m1", request_index: 0, request_at: "2026-01-01T00:00:00Z",
    observed_at: "2026-01-01T00:10:00Z", model: "claude-opus-5-5", input_uncached: 10, cache_read: 1000, cache_write: 0, output: 20, context_calls: [1010], context: 1010,
    side_iterations: {count: 2, estimated_cost_usd: 0.00005, cost_unknown_iterations: 1}, cost_usd: null, estimated_cost_usd: 0.00064, cost_kind: "estimated",
    usage_observation_status: "transcript", usage_error: null, attribution: {kind: "feature", feature_ids: [$f]}, purpose: "dispatch", stage: null, tool_calls: 1,
    tool_counts: {dispatch: 1}, emitted_tool_use_ids: [], consumed_tool_use_ids: [], envelope_ids: [], large_context_short_output: false, compactions: [], reference_reads: [], usage_sha: "a"}'
  jq -nc --arg f "$FID" '{schema_version: 1, request_key: "sess-fixture:m2", session_id: "sess-fixture", message_id: "m2", request_index: 1, request_at: "2026-01-01T00:01:00Z",
    observed_at: "2026-01-01T00:10:00Z", model: "claude-opus-5-5", input_uncached: 10, cache_read: 1000, cache_write: 0, output: 20, context_calls: [1010], context: 1010,
    side_iterations: {count: 0, estimated_cost_usd: 0, cost_unknown_iterations: 0}, cost_usd: null, estimated_cost_usd: 0.00064, cost_kind: "estimated",
    usage_observation_status: "transcript", usage_error: null, attribution: {kind: "shared", feature_ids: [$f, "other-feature"]}, purpose: "exploration", stage: null, tool_calls: 1,
    tool_counts: {exploration: 1}, emitted_tool_use_ids: [], consumed_tool_use_ids: [], envelope_ids: [], large_context_short_output: false, compactions: [], reference_reads: [], usage_sha: "b"}'
} > .agent-work/parent-usage.jsonl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(status)" = DONE ] || fail "D16: 원장 있는 실행이 DONE 이 아님(exit $rc, $(status)/$(reason))"
[ "$(grep -c . .agent-work/parent-usage.jsonl)" -eq 2 ] || fail "D16: 결속 세션이 없는데 수집이 원장에 행을 더함"
jq -e --slurpfile n "$TMP/report.no-parent" --slurpfile s .agent-work/usage-summary.json '.cost_summary as $c | $n[0].cost_summary as $o
  | $c.main_orchestrator.status == "partial" and $c.main_orchestrator == $s[0].main_orchestrator
  and $c.main_orchestrator.attributed.requests == 1 and ($c.main_orchestrator.attributed.estimated_cost_usd * 1000000 | round) == 640
  and ($c.main_orchestrator.attributed.total_estimated_cost_usd * 1000000 | round) == 690
  and $c.main_orchestrator.attributed.cost_unknown_requests == 0
  and $c.main_orchestrator.attributed.cost_unknown_requests_including_auxiliary == 1
  and ($c.main_orchestrator.attributed.auxiliary | .iterations == 2 and (.estimated_cost_usd * 1000000 | round) == 50 and .cost_unknown_iterations == 1)
  and $c.main_orchestrator.shared.requests == 1 and ($c.main_orchestrator.shared.total_estimated_cost_usd * 1000000 | round) == 640
  and $c.main_orchestrator.unobserved_sessions.sessions == 0
  and $c.parent.status == "partial" and $c.parent.metrics.requests == 2 and $c.parent.metrics.dispatches == 1
  and $c.observed == $o.observed and $c.by_role == $o.by_role and $c.model_invocations_total == $o.model_invocations_total
  and $s[0].invocations == $o.observed.invocations
  and (($c.combined_known_cost_usd_estimate - $c.observed.combined_cost_usd_estimate) * 1000000 | round) == 690
  and $c.feature_total == $s[0].feature_total and $c.combined_known_cost_usd_estimate == $c.feature_total.confirmed_cost_usd
  and (.source_usage | test("^[0-9a-f]{64}$"))
  and $c.not_included.parent_shared.requests == 1 and $c.not_included.parent_auxiliary_cost_unknown_iterations == 1
  and (.optimization_settings.compaction.policy_status | type) == "object" and (.optimization_settings.compaction.policy_status | has("claude_version") and has("status_lines") and (.claude_version == "unobserved") and (.status_lines | length) > 0)
  and (.source_parent_usage | test("^[0-9a-f]{64}$"))' "$REPORT" >/dev/null \
  || fail "D16: 원장 있는 보고서의 부모 블록·자식 합계 불일치: $(jq -c '.cost_summary | {main_orchestrator, parent: (.parent | {status, metrics: (.metrics | {requests, dispatches})}), combined_known_cost_usd_estimate, observed}' "$REPORT")"
grep -qF '메인 오케스트레이터 귀속 추정 $0.0007(요청 1건, partial · 부분 집계' "$TMP/run.log" || fail "D16: 비용 줄에 부모 귀속 추정이 없음: $(grep '비용(usage_summary' "$TMP/run.log")"
# 이미 만든 보고서를 재사용해도 부모 관측은 현재 원장 기준이다 — 원장이 그대로면 보고서를 다시 쓰지 않고, 늦게 관측된 부모 요청(새 행)이 생기면 다시 만든다
cp "$REPORT" "$TMP/report.parent-1"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && cmp -s "$REPORT" "$TMP/report.parent-1" || fail "D16: 원장이 그대로인데 보고서가 다시 만들어짐(exit $rc)"
jq -nc --arg f "$FID" '{schema_version: 1, request_key: "sess-fixture:m3", session_id: "sess-fixture", message_id: "m3", request_index: 2, request_at: "2026-01-01T00:02:00Z",
    observed_at: "2026-01-01T00:20:00Z", model: "claude-opus-5-5", input_uncached: 10, cache_read: 1000, cache_write: 0, output: 20, context_calls: [1010], context: 1010,
    side_iterations: {count: 0, estimated_cost_usd: 0, cost_unknown_iterations: 0}, cost_usd: null, estimated_cost_usd: 0.00064, cost_kind: "estimated",
    usage_observation_status: "transcript", usage_error: null, attribution: {kind: "feature", feature_ids: [$f]}, purpose: "dispatch", stage: null, tool_calls: 1,
    tool_counts: {dispatch: 1}, emitted_tool_use_ids: [], consumed_tool_use_ids: [], envelope_ids: [], large_context_short_output: false, compactions: [], reference_reads: [], usage_sha: "c"}' >> .agent-work/parent-usage.jsonl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && jq -e '.cost_summary.main_orchestrator.attributed.requests == 2 and .source_parent_usage != null' "$REPORT" >/dev/null \
  && [ "$(jq -r '.source_parent_usage' "$REPORT")" != "$(jq -r '.source_parent_usage' "$TMP/report.parent-1")" ] \
  || fail "D16: 늦게 관측된 부모 요청이 이미 만든 보고서에 반영되지 않음(exit $rc): $(jq -c '.cost_summary.main_orchestrator.attributed' "$REPORT")"
# 원장 행이 늘지 않아도 결속 세션이 바뀌면(전사 없는 새 세션이 결속됨 → 미관측) 재사용하지 않고 현재 부모 요약으로 다시 만든다
cp "$REPORT" "$TMP/report.parent-2"
jq -nc '{session_id: "sess-unseen-d16", claude_pid: 1, kind: "run", started_at: "2026-01-01T00:30:00Z"}' >> .agent-work/parent-sessions.jsonl
rc="$(run_runner)"
[ "$rc" -eq 0 ] && [ "$(grep -c . .agent-work/parent-usage.jsonl)" -eq 3 ] \
  && jq -e '.cost_summary.parent.unobserved_sessions | map(.session_id) | index("sess-unseen-d16") != null' "$REPORT" >/dev/null \
  && [ "$(jq -r '.source_parent_usage' "$REPORT")" != "$(jq -r '.source_parent_usage' "$TMP/report.parent-2")" ] \
  || fail "D16: 행이 늘지 않는 결속 세션 변화(미관측 세션 추가)가 이미 만든 보고서에 반영되지 않음(exit $rc): $(jq -c '.cost_summary.parent.unobserved_sessions' "$REPORT")"
# 원장 행과 전사 경로가 그대로여도, 이전에 관측한 결속 전사를 지금 읽지(파싱하지) 못하면 재사용하지 않고 보고서에 재관측 못 한 세션으로 남긴다
mkdir -p "$TMP/cc-d16/projects/p"
jq -nc '{type: "assistant", isSidechain: false, timestamp: "2026-01-01T00:40:00Z", requestId: "r-t1", version: "9.9.9",
  message: {id: "m-t1", model: "claude-opus-5-5", role: "assistant", content: [{type: "text", text: "x"}],
  usage: {input_tokens: 1, cache_read_input_tokens: 10, cache_creation_input_tokens: 0, output_tokens: 2}}}' > "$TMP/cc-d16/projects/p/sess-d16-t.jsonl"
jq -nc '{session_id: "sess-d16-t", claude_pid: 1, kind: "run", started_at: "2026-01-01T00:40:00Z"}' >> .agent-work/parent-sessions.jsonl
export CLAUDE_CONFIG_DIR="$TMP/cc-d16"
rc="$(run_runner)"
[ "$rc" -eq 0 ] && jq -e '.cost_summary.parent.collection.sessions | map(select(.session_id == "sess-d16-t" and .status == "observed" and .not_reobserved == 0)) | length == 1' "$REPORT" >/dev/null \
  || { unset CLAUDE_CONFIG_DIR; fail "D16: 읽을 수 있는 결속 전사가 보고서 parent.collection 에 관측으로 남지 않음(exit $rc)"; }
cp "$REPORT" "$TMP/report.parent-3"; ledger_sum="$(shasum -a 256 < .agent-work/parent-usage.jsonl)"
printf 'not json at all\n{"truncated":\n' > "$TMP/cc-d16/projects/p/sess-d16-t.jsonl"
rc="$(run_runner)"
unset CLAUDE_CONFIG_DIR
[ "$rc" -eq 0 ] && [ "$(shasum -a 256 < .agent-work/parent-usage.jsonl)" = "$ledger_sum" ] \
  && jq -e '.cost_summary.parent.collection.sessions | map(select(.session_id == "sess-d16-t" and .not_reobserved == 1)) | length == 1' "$REPORT" >/dev/null \
  && [ "$(jq -r '.source_parent_usage' "$REPORT")" != "$(jq -r '.source_parent_usage' "$TMP/report.parent-3")" ] \
  || fail "D16: 원장이 그대로인 채 결속 전사를 읽지 못하게 된 변화가 이미 만든 보고서에 반영되지 않음(exit $rc): $(jq -c '.cost_summary.parent.collection' "$REPORT")"
rm -f .agent-work/parent-usage.jsonl .agent-work/parent-sessions.jsonl
pass "D16: 부모 원장 없음 → main_orchestrator 는 기존 unobserved 객체·기존 cost_summary 값 그대로 + parent·optimization_settings·role_prompt_delivery / 원장 있음 → 귀속·공유 분리, 자식 합계 불변, combined_known = feature_total 의 확인액"

echo "[SMOKE DONE] tests/smoke-post-run-report.sh — 임시 디렉터리: $TMP"
