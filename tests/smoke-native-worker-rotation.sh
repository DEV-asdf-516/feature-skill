#!/usr/bin/env bash
# =============================================================
# native Agent 워커 스모크 — E2·N(세션 교체 판단) (모델 호출 0회). 사례 설명·공용 fixture 는 tests/native-worker-common.sh.
# 분할: 아래 묶음마다 run-smokes 의 작업 하나(tests/case-select.sh). 묶음마다 공용 준비를 다시 하고, 묶음 사이에는 상태를 넘기지 않는다.
# smoke-shards: e2 | n | n-recheck | n-final | c14
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/case-select.sh"   # 공용 준비가 작업 디렉터리를 옮기기 전에 읽는다
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/native-worker-common.sh" || exit 1

# 사례마다 같은 입력으로 다시 만드는 러너 상태는 처음 한 번만 만들고 사본으로 복원한다 — 그 실행이 쓴 판정 입력 전부:
# .agent-work·src·git index·agent 정의(.claude/agents)·transcript(뒤 사례가 같은 agent 를 RESUME 하며 덧붙인 줄이 다음 복원에 섞이지 않게).
# 교체 임계치 환경값은 첫 실행이 기록하지 않고 수용·경계 시점에만 읽으므로(worker-session.sh) 첫 요청 상태를 임계치가 다른 사례끼리 나눠 써도 된다.
snap_save() {
  mkdir -p "$1" && cp -R .agent-work "$1/aw" && cp -R src "$1/src" && cp .git/index "$1/index" && cp -R .claude/agents "$1/agents" \
    && cp -R "$TMP/transcripts" "$1/transcripts" || fail "스냅숏 저장 실패: $1"
}
snap_restore() {
  rm -rf .agent-work src .claude/agents "$TMP/transcripts" && cp -R "$1/aw" .agent-work && cp -R "$1/src" src && cp "$1/index" .git/index \
    && cp -R "$1/agents" .claude/agents && cp -R "$1/transcripts" "$TMP/transcripts" || fail "스냅숏 복원 실패: $1"
}
unit01_requested() { # 사례 — reset_tree 뒤 첫 실행(unit 01 NEW 요청)까지
  reset_tree
  if [ -d "$TMP/snap-unit01" ]; then snap_restore "$TMP/snap-unit01"; RC=42
  else run; expect_req 01-intake worker NEW "$1"; snap_save "$TMP/snap-unit01"
  fi
  expect_req 01-intake worker NEW "$1"
}

# N·C14 묶음이 함께 쓰는 값과 도우미 — 묶음 밖에 둔다
N_BIG='{"input_tokens":0,"cache_read_input_tokens":850000,"cache_creation_input_tokens":0,"output_tokens":5}'   # 본 모델 호출 하나의 컨텍스트 850000(T 기본 1000000 미만, C 기본 240000 이상)
N_COMPACT='{"type":"system","subtype":"compact_boundary","content":"Conversation compacted","compactMetadata":{"trigger":"auto","preTokens":850000}}'
n_rotated() { # 사례 — 교체 뒤 상태: handoff 세대 2·은퇴한 원장 .gen1·저널 세대 2
  jq -e '.generation==2' .agent-work/worker-handoff.json >/dev/null 2>&1 && [ -f .agent-work/.session-feature-worker.native.json.gen1 ] \
    && [ "$(jq -r '.generation' .agent-work/worker-session.json)" = 2 ] || fail "$1: handoff 세대 2·은퇴한 원장(.gen1)·저널 세대 2 가 아님"
}
n_kept() { # 사례 — 세션 유지: unit 02 가 같은 Agent RESUME, handoff·보류 로그 없음
  expect_req 02-drop worker RESUME "$1"
  [ ! -e .agent-work/worker-handoff.json ] && ! grep -q '세션 교체 판단 보류' "$TMP/run.log" || fail "$1: 교체됐거나 판단 보류 로그가 남음"
}
n_unit01() { # unit 01 을 한 번 수용시킨다(환경의 SIM_USAGE_1/2·SIM_MID 그대로) — 뒤의 run 은 호출자가 한다
  unit01_requested "N"
  SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "N: unit01 dispatch 실패"
}
n_row() { jq -cs --arg u "$1" '[ .[] | select(.role=="WORKER" and .unit_id==$u) ] | last' .agent-work/usage.jsonl; }


if smoke_case e2; then
# ================= E2. 세션 교체 판단의 컨텍스트 측정은 비용 관측 판정과 분리된다 =================
# 비용을 추정할 수 없는 호출(usage 관측 partial)이어도, 마지막 본 모델 호출의 입력이 검증되면 그 값으로 교체를 판단한다.
# 보조 모델 호출이 낀 요청의 usage 합계는 본 모델 호출 여러 번의 합이다(아래 fixture: 합계 186255, 마지막 본 모델 호출 97612) — 합계로 판단하면 안 된다.
e2_row() { jq -cs --arg l "$(cat ".agent-work/units/$1/last-usage-label")" '[ .[] | select(.role=="WORKER" and .label==$l) ] | last' .agent-work/usage.jsonl; }   # 그 unit 의 마지막 워커 호출 행
e2_unit01() { # 임계치  unit01-보고-요청-usage  [unit01-작업-요청-usage]
  export WORKER_SESSION_ROTATE_INPUT_TOKENS="$1"
  unit01_requested "E2"
  SIM_USAGE_2="$2" SIM_USAGE_1="${3:-$SIM_USAGE_1_DEFAULT}" SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "E2: dispatch 실패"
  run
}
E2_STD='"cache_creation":{"ephemeral_5m_input_tokens":0,"ephemeral_1h_input_tokens":0},"speed":"standard","inference_geo":"global"'
E2_ADVISOR="{\"input_tokens\":4,\"cache_read_input_tokens\":186251,\"cache_creation_input_tokens\":0,\"output_tokens\":411,$E2_STD,\"iterations\":[
  {\"type\":\"message\",\"input_tokens\":2,\"output_tokens\":121,\"cache_read_input_tokens\":88641,\"cache_creation_input_tokens\":0},
  {\"type\":\"advisor_message\",\"model\":\"claude-fable-5-2\",\"input_tokens\":96060,\"output_tokens\":10356,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0},
  {\"type\":\"message\",\"input_tokens\":2,\"output_tokens\":290,\"cache_read_input_tokens\":97610,\"cache_creation_input_tokens\":0}]}"
# (1) 보조 모델 호출 포함, 마지막 본 모델 컨텍스트 97612 < 임계치 100000 → 유지. 요청 합계(186255)로 판단했다면 교체됐을 값이다
E2_VALID_FIRST='{"input_tokens":10,"cache_read_input_tokens":1000,"cache_creation_input_tokens":100,"output_tokens":50,"cache_creation":{"ephemeral_5m_input_tokens":100,"ephemeral_1h_input_tokens":0},"speed":"standard","inference_geo":"global"}'
e2_unit01 100000 "$E2_ADVISOR" "$E2_VALID_FIRST"; expect_req 02-drop worker RESUME "E2-1(유지)"
e2_row 01-intake | jq -e '.cost_kind=="estimated" and .usage_observation_status=="transcript" and .context_last_turn==97612
    and .context_source=="last_message_iteration" and .input_uncached==14 and .usage_breakdown.advisor_requests==1' >/dev/null \
  || fail "E2-1: Advisor 비용과 마지막 본 모델 컨텍스트(97612)가 분리되지 않음: $(e2_row 01-intake)"
[ ! -e .agent-work/worker-handoff.json ] && ! grep -q '세션 교체 판단 보류' "$TMP/run.log" || fail "E2-1: 임계치 미만인데 교체됐거나, 측정값 없이 '판단 보류' 로 유지됨"
# (2) 같은 전사, 임계치 97612 → 다음 unit 에서 교체
e2_unit01 97612 "$E2_ADVISOR" "$E2_VALID_FIRST"; expect_req 02-drop worker NEW "E2-2(교체)"
jq -e '.generation==2 and .last_completed_unit=="01-intake" and .next_unit=="02-drop"' .agent-work/worker-handoff.json >/dev/null && [ -f .agent-work/.session-feature-worker.native.json.gen1 ] \
  || fail "E2-2: 임계치 이상인데 handoff·세대 교체가 없음"
# native 워커의 교체 근거는 unit·세대·Agent 의 모든 호출 행의 context_peak 이다(design 7절 — 수치·교체 여부는 그대로, 근거 문구만 native 판정으로 바뀐다)
grep -qF '세션 교체 예약: context_peak(호출 안 최대 컨텍스트 — 누적 과금 입력 아님, unit 01-intake generation 1 호출 1건) 97612tok ≥ 고정 임계치 97612tok(창 크기 관측 불가 — 비율 미적용)' "$TMP/run.log" \
  || fail "E2-2: 교체 근거가 본 모델 호출의 실측 최대(97612)·고정 임계치 문구가 아님"
# (3) 앞선 요청의 usage 가 불완전(필수 필드 누락), 마지막 요청은 정상 → 확인된 비용만 남고, 컨텍스트는 판단 가능(2005 ≥ 2005 → 교체 / 2005 < 2006 → 유지)
E2_BROKEN_FIRST='{"input_tokens":10,"output_tokens":50}'
e2_unit01 2005 "$SIM_USAGE_2_DEFAULT" "$E2_BROKEN_FIRST"; expect_req 02-drop worker NEW "E2-3(교체)"
e2_row 01-intake | jq -e '.cost_kind=="estimated" and .usage_observation_status=="partial"
    and ((.estimated_cost_usd-0.00182)|fabs)<1e-12 and .usage_breakdown.unknown_components==1
    and .context_last_turn==2005 and .context_source=="last_request_usage"' >/dev/null \
  || fail "E2-3: 앞선 요청이 불완전할 때 마지막 요청의 확인된 비용과 컨텍스트가 남지 않음: $(e2_row 01-intake)"
e2_unit01 2006 "$SIM_USAGE_2_DEFAULT" "$E2_BROKEN_FIRST"; expect_req 02-drop worker RESUME "E2-3(유지)"
[ ! -e .agent-work/worker-handoff.json ] && ! grep -q '세션 교체 판단 보류' "$TMP/run.log" || fail "E2-3: 임계치 미만 유지가 측정값에 근거하지 않음"
# (4) 마지막 본 모델 호출이 불완전 → 비용 unknown, context_last_turn·context_source 는 null. native 판정은 그 호출의 모든 본 모델 호출을 보므로(design 7절)
#     첫 요청(유효, 1110)이 관측값이 되어 임계치 1 에서 교체된다(종전: 마지막 호출만 보아 판단 보류). 둘째 변형은 유효한 본 모델 항목 88643 이 peak 이다
e2_n=0
for e2_bad in '{"input_tokens":5,"output_tokens":70}' \
              "{\"input_tokens\":4,\"cache_read_input_tokens\":186251,\"cache_creation_input_tokens\":0,\"output_tokens\":411,$E2_STD,\"iterations\":[{\"type\":\"message\",\"input_tokens\":2,\"output_tokens\":121,\"cache_read_input_tokens\":88641,\"cache_creation_input_tokens\":0},{\"type\":\"message\",\"input_tokens\":2,\"output_tokens\":290,\"cache_creation_input_tokens\":0}]}" \
              "{\"input_tokens\":4,\"cache_read_input_tokens\":186251,\"cache_creation_input_tokens\":0,\"output_tokens\":411,$E2_STD,\"iterations\":[{\"type\":\"advisor_message\",\"input_tokens\":96060,\"output_tokens\":10356,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}]}" \
              "{\"input_tokens\":5,\"cache_read_input_tokens\":2000,\"cache_creation_input_tokens\":0,\"output_tokens\":70,$E2_STD,\"iterations\":\"n/a\"}" \
              "{\"input_tokens\":5,\"cache_read_input_tokens\":2000,\"cache_creation_input_tokens\":0,\"output_tokens\":70,$E2_STD,\"iterations\":[null,{\"type\":\"message\",\"input_tokens\":\"x\",\"cache_read_input_tokens\":2000,\"cache_creation_input_tokens\":0}]}"; do
  e2_n=$((e2_n + 1)); e2_peak=1110; [ "$e2_n" != 2 ] || e2_peak=88643
  e2_unit01 1 "$e2_bad"; expect_req 02-drop worker NEW "E2-4(첫 요청 관측으로 교체)"
  [ "$(e2_row 01-intake | jq -r '[.cost_kind, .context_last_turn, .context_source, .success, .context_peak] | @csv')" = "\"unknown\",,,true,$e2_peak" ] \
    || fail "E2-4: 불완전한 마지막 호출에서 context_last_turn 이 기록됐거나 context_peak 이 $e2_peak 이 아님: $(e2_row 01-intake) ← $e2_bad"
  jq -e '.generation==2 and .last_completed_unit=="01-intake"' .agent-work/worker-handoff.json >/dev/null && ! grep -q '세션 교체 판단 보류' "$TMP/run.log" \
    || fail "E2-4: 앞선 유효 관측이 있는데 교체되지 않았거나 판단 보류 로그가 남음 ← $e2_bad"
done
# (4b) 유효한 관측 없음 → 판단 보류: 첫 요청도 불완전하면 어느 본 모델 호출도 쓸 수 없다 → context_peak null, 보류 로그, 세션 유지(측정값이 없다고 새 세션을 만들지 않는다)
for e2_bad in '{"input_tokens":5,"output_tokens":70}' \
              "{\"input_tokens\":4,\"cache_read_input_tokens\":186251,\"cache_creation_input_tokens\":0,\"output_tokens\":411,$E2_STD,\"iterations\":[{\"type\":\"advisor_message\",\"input_tokens\":96060,\"output_tokens\":10356,\"cache_read_input_tokens\":0,\"cache_creation_input_tokens\":0}]}" \
              "{\"input_tokens\":5,\"cache_read_input_tokens\":2000,\"cache_creation_input_tokens\":0,\"output_tokens\":70,$E2_STD,\"iterations\":\"n/a\"}" \
              "{\"input_tokens\":5,\"cache_read_input_tokens\":2000,\"cache_creation_input_tokens\":0,\"output_tokens\":70,$E2_STD,\"iterations\":[null,{\"type\":\"message\",\"input_tokens\":\"x\",\"cache_read_input_tokens\":2000,\"cache_creation_input_tokens\":0}]}"; do
  e2_unit01 1 "$e2_bad" "$E2_BROKEN_FIRST"; expect_req 02-drop worker RESUME "E2-4b(보류)"
  [ "$(e2_row 01-intake | jq -r '[.context_peak, .context_last_turn] | @csv')" = ',' ] || fail "E2-4b: 유효한 호출이 없는데 관측값이 기록됨: $(e2_row 01-intake) ← $e2_bad"
  [ ! -e .agent-work/worker-handoff.json ] && grep -q '\[WARN\] 세션 교체 판단 보류' "$TMP/run.log" && [ -f .agent-work/units/01-intake/done.json ] \
    || fail "E2-4b: 측정값이 없는데 교체됐거나 보류 로그·unit 완료가 없음 ← $e2_bad"
done
# (5) 보조 모델 호출이 없는 정상 호출: 비용 추정·교체 동작 그대로(2005 ≥ 2005 → 교체, 2005 < 2006 → 유지). iterations 가 type message 하나뿐인 요청도 정상 관측이다
e2_unit01 2005 "$SIM_USAGE_2_DEFAULT" "$E2_VALID_FIRST"; expect_req 02-drop worker NEW "E2-5(교체)"
[ "$(e2_row 01-intake | jq -r '[.usage_observation_status, .usage_error, .context_last_turn, .context_source] | @csv')" = '"transcript",,2005,"last_request_usage"' ] || fail "E2-5: 정상 호출의 행이 달라짐: $(e2_row 01-intake)"
e2_unit01 2006 "$SIM_USAGE_2_DEFAULT" "$E2_VALID_FIRST"; expect_req 02-drop worker RESUME "E2-5(유지)"
[ ! -e .agent-work/worker-handoff.json ] || fail "E2-5: 임계치 미만인데 교체됨"
e2_unit01 2005 "{\"input_tokens\":5,\"cache_read_input_tokens\":2000,\"cache_creation_input_tokens\":0,\"output_tokens\":70,$E2_STD,\"iterations\":[{\"type\":\"message\",\"input_tokens\":5,\"output_tokens\":70,\"cache_read_input_tokens\":2000,\"cache_creation_input_tokens\":0}]}" \
  "{\"input_tokens\":10,\"cache_read_input_tokens\":1000,\"cache_creation_input_tokens\":100,\"output_tokens\":50,\"cache_creation\":{\"ephemeral_5m_input_tokens\":100,\"ephemeral_1h_input_tokens\":0},\"speed\":\"standard\",\"inference_geo\":\"global\"}"
expect_req 02-drop worker NEW "E2-5(iterations 가 본 모델 호출뿐 — 교체)"
[ "$(e2_row 01-intake | jq -r '[.cost_kind, .usage_observation_status, .context_last_turn, .context_source] | @csv')" = '"estimated","transcript",2005,"last_message_iteration"' ] || fail "E2-5: 본 모델 호출뿐인 iterations 가 정상 관측·추정이 아님: $(e2_row 01-intake)"
unset WORKER_SESSION_ROTATE_INPUT_TOKENS
pass "E2. 컨텍스트 측정 분리 — 보조 모델 호출 포함(97612: 미만 유지·이상 교체, 합계 186255 미사용), 앞선 요청 불완전(판단 가능), 마지막 호출 불완전(앞선 유효 관측으로 판단), 유효 관측 없음(판단 보류·세션 유지), 정상 호출(기존 동작)"
smoke_case_done e2; fi

if smoke_case n; then
# ================= N. native 워커의 교체 판단 — unit·세대·Agent 의 모든 호출 행, 비율·고정 임계치·절대 상한, 경계 재평가 =================
# (비율) 창 크기가 있는 행(실제 native 행은 창 크기를 내지 않으므로 픽스처 행)이 비율 0.8 이상 → 교체. T 는 아주 크게, 상한은 끔
export WORKER_SESSION_ROTATE_INPUT_TOKENS=999999999 WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=0
n_unit01
jq -nc --arg a "$SIM_LAST_AGENT" '{role:"WORKER", backend:"claude_native", cli:"claude_native", label:"fixture-ratio", unit_id:"01-intake", worker_generation:1, agent_id:$a,
  context_peak:800, context_last_turn:800, context_window:1000, context_window_source:"fixture"}' >> .agent-work/usage.jsonl
echo 'not json {' >> .agent-work/usage.jsonl   # 읽을 수 없는 줄은 건너뛴다 — 증거 전체를 버리지 않는다
run; expect_req 02-drop worker NEW "N-비율"
n_rotated "N-비율"
jq -e '.rotations | length == 1 and .[0].reasons == ["ratio"] and .[0].from_generation == 1 and .[0].to_generation == 2 and .[0].next_unit == "02-drop"
  and .[0].observed.context_window == 1000 and .[0].observed.context_window_source == "fixture" and .[0].thresholds.context_ratio == 0.8 and .[0].thresholds.native_max_context_tokens == 0' \
  .agent-work/worker-session.json >/dev/null || fail "N-비율: rotations 기록이 비율 교체가 아님: $(jq -c '.rotations' .agent-work/worker-session.json)"
grep -qF '비율 0.8(창 1000tok)' "$TMP/run.log" || fail "N-비율: 교체 근거에 비율·창 크기가 없음"
unset WORKER_SESSION_ROTATE_INPUT_TOKENS WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS
pass "N-비율. 창 크기가 있는 행 → 비율 0.8 로 교체, rotations.reasons [ratio], 읽을 수 없는 줄은 건너뜀"

# (절대 상한 + 기본값) 템플릿 config.sh 에 새 설정 줄이 없어도 240000 — context_peak 240000(T 기본 1000000 미만) → 교체
N_MID='{"input_tokens":0,"cache_read_input_tokens":240000,"cache_creation_input_tokens":0,"output_tokens":5}'
cp "$CFG" "$TMP/cfg.orig"
grep -v '^WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=' "$TMP/cfg.orig" > "$CFG"
! grep -q '^WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=' "$CFG" || fail "N-상한: 픽스처 — 설정 줄을 빼지 못함"
SIM_USAGE_1="$N_MID" n_unit01
run; expect_req 02-drop worker NEW "N-상한"
n_rotated "N-상한"
jq -e '.rotations | length == 1 and .[0].reasons == ["native_absolute_cap"] and .[0].thresholds.native_max_context_tokens == 240000
  and .[0].thresholds.rotate_input_tokens == 1000000 and .[0].observed.context_peak == 240000 and .[0].observed.context_window == null and .[0].observed.context_window_source == null' \
  .agent-work/worker-session.json >/dev/null || fail "N-상한: rotations 기록이 절대 상한(기본 240000) 교체가 아님: $(jq -c '.rotations' .agent-work/worker-session.json)"
grep -qF 'context_peak(호출 안 최대 컨텍스트 — 누적 과금 입력 아님, unit 01-intake generation 1 호출 1건) 240000tok ≥ native 절대 상한 240000tok' "$TMP/run.log" || fail "N-상한: 교체 근거 문구가 다름"
cp "$TMP/cfg.orig" "$CFG"
pass "N-상한. 설정 줄이 없는 config.sh 에서도 절대 상한 240000 → context_peak 240000 으로 교체, rotations.reasons [native_absolute_cap]"

# 명시한 기존 상한을 유지한다.
export WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=400000
SIM_USAGE_1="$N_MID" n_unit01; run; n_kept "N-명시상한"
unset WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS
pass "N-명시상한. 240000 < 프로젝트 지정 상한 400000 → 세션 유지"

# (절대 상한 경계) 기본 설정에서 context_peak 239999(상한 240000 바로 아래) → 유지
SIM_USAGE_1='{"input_tokens":0,"cache_read_input_tokens":239999,"cache_creation_input_tokens":0,"output_tokens":5}' n_unit01; run; n_kept "N-상한경계"
pass "N-상한경계. context_peak 239999 < 기본 상한 240000 → 세션 유지(RESUME)"

# (모든 임계치 미만) 기본 설정·sim 기본 usage → 유지
n_unit01; run; n_kept "N-미만"
pass "N-미만. 모든 임계치 미만 → 세션 유지(RESUME), handoff·보류 로그 없음"

# (압축) 한 호출 안에 850000 요청 → compact_boundary → 낮은 마지막 요청: 마지막 호출만 보면 놓치는 초과를 context_peak 이 잡는다
SIM_USAGE_1="$N_BIG" SIM_MID="$N_COMPACT" n_unit01
run; expect_req 02-drop worker NEW "N-압축"
n_rotated "N-압축"
n_row 01-intake | jq -e '.context_last_turn == 2005 and .context_peak == 850000 and .context_compacted == true and .context_compactions == 1 and .compaction_pre_tokens == 850000' >/dev/null \
  || fail "N-압축: 행의 마지막 컨텍스트·peak·압축 관측이 다름: $(n_row 01-intake)"
jq -e '.rotations[0].observed | .compactions == 1 and .compaction_pre_tokens == 850000 and .context_last_turn == 2005' .agent-work/worker-session.json >/dev/null \
  || fail "N-압축: rotations 의 압축 관측이 다름: $(jq -c '.rotations' .agent-work/worker-session.json)"
pass "N-압축. 압축 뒤 마지막 호출이 낮아도 context_peak 850000 → 교체, rotations 에 압축 1회 기록"

# (앞 호출 초과 → 수정 진행 중 → 마지막 감소) 초과는 unit 진행 중에는 교체를 일으키지 않고, 증거로 남아 unit 경계에서 교체한다
reset_tree; touch "$MOCK_STATE/fail-test-01"
run; expect_req 01-intake worker NEW "N-진행"
SIM_USAGE_1="$N_BIG" SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "N-진행: dispatch 실패"; n_agent="$SIM_LAST_AGENT"
run; expect_req 01-intake test-fix-01 RESUME "N-진행/test-fix"
[ "$(req_get '.resume_agent_id')" = "$n_agent" ] && [ ! -e .agent-work/worker-handoff.json ] || fail "N-진행: unit 진행 중(test-fix)에 교체됨"
n_id="$(req_get '.request_id')"
run; expect_req 01-intake test-fix-01 RESUME "N-진행/test-fix 재실행"
[ "$(req_get '.request_id')" = "$n_id" ] || fail "N-진행: 결과 없는 재실행이 새 요청을 냄"
SIM_SIDE='echo "fix 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "N-진행: test-fix dispatch 실패"
run; expect_req 02-drop worker NEW "N-진행/unit02"
n_rotated "N-진행"
jq -e '.rotations[0] | .reasons == ["native_absolute_cap"] and .observed.context_peak == 850000 and .observed.context_last_turn == 2005' .agent-work/worker-session.json >/dev/null \
  || fail "N-진행: 앞선 호출의 peak(850000)·마지막 호출의 context_last_turn(2005)이 기록되지 않음: $(jq -c '.rotations' .agent-work/worker-session.json)"
pass "N-진행. 워커 턴이 초과 → test-fix 는 같은 Agent(교체 없음) → 마지막 호출이 낮아도 unit 경계에서 교체"

# (누적만 초과) 두 요청 각각 T 미만·합은 T 이상 → 유지(누적 입력은 컨텍스트 크기가 아니다)
export WORKER_SESSION_ROTATE_INPUT_TOKENS=1500 WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=0
N_HALF='{"input_tokens":0,"cache_read_input_tokens":1000,"cache_creation_input_tokens":0,"output_tokens":5}'
SIM_USAGE_1="$N_HALF" SIM_USAGE_2="$N_HALF" n_unit01; run; n_kept "N-누적"
n_row 01-intake | jq -e '.input_effective >= 1500 and .context_peak == 1000' >/dev/null || fail "N-누적: 행의 누적 입력·peak 이 픽스처와 다름: $(n_row 01-intake)"
unset WORKER_SESSION_ROTATE_INPUT_TOKENS WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS
pass "N-누적. 요청별 컨텍스트는 T 미만·누적만 T 이상 → 유지"

smoke_case_done n; fi
if smoke_case n-recheck || smoke_case n-final; then
# 경계 재평가 사례의 공통 준비: unit 01 을 상한 꺼짐으로 마쳐(850000 < T, 유지) unit 02 요청이 나온 뒤 그 요청을 치운다. 상한은 기본값(240000)으로 돌아오므로 다음 실행에서 재평가가 교체 조건을 충족한다.
# n_tree = unit 01 의 완료 tree(저널 기록), N_LEDGER = 현재 native 원장
N_LEDGER=.agent-work/.session-feature-worker.native.json
n_recheck_setup() { # 사례
  if [ -d "$TMP/snap-recheck" ]; then
    reset_tree; snap_restore "$TMP/snap-recheck"
  else
    export WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=0
    SIM_USAGE_1="$N_BIG" n_unit01; run; n_kept "$1/유지"
    unset WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS
    discard; snap_save "$TMP/snap-recheck"
  fi
  n_tree="$(jq -r '.last_completed_tree' .agent-work/worker-session.json)"; n="$(req_count)"
}
n_interrupted_after_done() { # 테스트 픽스처: unit 01 의 done.json 뒤·저널 갱신 전에 중단됐고 unit 02 는 시작하지 않은 상태(저널 완료 기록 없음, units/02-drop 없음)
  jq '.last_completed_unit_id = null | .last_completed_tree = null' .agent-work/worker-session.json > "$TMP/ws.json" && cp "$TMP/ws.json" .agent-work/worker-session.json
  rm -rf .agent-work/units/02-drop
}
n_snapshot() { cp "$N_LEDGER" "$TMP/ledger.snap" && cp .agent-work/worker-session.json "$TMP/journal.snap"; }
n_untouched() { # 사례 — 원장·저널이 스냅샷과 같고 은퇴 원장·handoff·새 요청이 없다
  cmp -s "$N_LEDGER" "$TMP/ledger.snap" && cmp -s .agent-work/worker-session.json "$TMP/journal.snap" \
    && [ ! -e "$N_LEDGER.gen1" ] && [ ! -e .agent-work/worker-handoff.json ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] \
    || fail "$1: 원장·저널이 바뀌었거나 은퇴 원장·handoff·새 요청이 생김 (요청 $(req_count)개)"
}
fi
if smoke_case n-recheck; then

# (경계 재평가 — 저널 일치) 그대로 재실행 → unit 02 시작 전에 unit 01 의 증거로 교체. 이어서 그 NEW 요청을 치우고 두 번 더 실행해도 다시 교체하지 않는다
n_recheck_setup "N-재평가"
run; expect_req 02-drop worker NEW "N-재평가"
n_rotated "N-재평가"
grep -qF '세션 교체 경계 재평가: unit 02-drop 시작 전 직전 unit 01-intake 의 증거로 교체한다' "$TMP/run.log" || fail "N-재평가: 재평가 로그가 없음"
jq -e --arg t "$n_tree" '.last_completed_unit == "01-intake" and .next_unit == "02-drop" and .source_tree == $t' .agent-work/worker-handoff.json >/dev/null \
  || fail "N-재평가: handoff 가 직전 unit·저널의 완료 tree 를 가리키지 않음: $(cat .agent-work/worker-handoff.json)"
for n_i in 1 2; do
  discard; run; expect_req 02-drop worker NEW "N-재평가/반복 $n_i"
done
jq -e '.generation == 2 and (.rotations | length == 1)' .agent-work/worker-session.json >/dev/null && [ ! -e "$N_LEDGER.gen2" ] \
  || fail "N-재평가: 재평가 반복에서 중복 교체됨: $(jq -c '{generation, rotations:(.rotations|length)}' .agent-work/worker-session.json)"
pass "N-재평가. 경계 판단이 빠진 경계(설정 변경 뒤 재실행) → 다음 unit 시작 전 재평가로 교체(source tree = 완료 tree), 재실행 반복에도 세대 2·rotations 1건"

# (경계 재평가 — 완료 직후 중단, 정상 재개) done.json 뒤·저널 갱신 전 중단 → source tree = unit 01 의 완료 tree 증거(done-tree.json, done.json 과 같은 completed_at)
n_recheck_setup "N-재평가2"
jq -e --arg t "$n_tree" --arg at "$(jq -r '.completed_at' .agent-work/units/01-intake/done.json)" '.version == 1 and .unit_id == "01-intake" and .tree == $t and .completed_at == $at' \
  .agent-work/units/01-intake/done-tree.json >/dev/null || fail "N-재평가2: unit 01 의 완료 tree 증거가 done.json·저널과 묶이지 않음: $(cat .agent-work/units/01-intake/done-tree.json 2>/dev/null)"
n_interrupted_after_done
run; expect_req 02-drop worker NEW "N-재평가2"
n_rotated "N-재평가2"
jq -e --arg t "$n_tree" '.last_completed_unit == "01-intake" and .source_tree == $t' .agent-work/worker-handoff.json >/dev/null \
  || fail "N-재평가2: handoff source_tree 가 unit 01 의 완료 tree 가 아님: $(cat .agent-work/worker-handoff.json)"
pass "N-재평가2. 완료 직후 중단(저널 갱신 전) → 재평가가 완료 tree 증거로 교체, 새 세대 handoff 검증 통과"

# (경계 재평가 — 완료 직후 중단 + 외부 tree 변경) 재실행 시점의 tree 를 이관 기준으로 삼지 않는다 → 새 세대 handoff 검증에서 WORKER_SESSION_MISMATCH, 새 Agent 요청 없음
n_recheck_setup "N-재평가-외부"
n_interrupted_after_done
echo "external edit" >> src/u02.txt
run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] \
  || fail "N-재평가-외부: 중단 뒤 바뀐 tree 위에서 fresh Agent 요청이 나감 (rc $RC, $(reason), 요청 $(req_count)개)"
jq -e --arg t "$n_tree" '.source_tree == $t' .agent-work/worker-handoff.json >/dev/null \
  || fail "N-재평가-외부: handoff source_tree 가 완료 tree 가 아님(재실행 시점 tree 를 인정함): $(cat .agent-work/worker-handoff.json)"
pass "N-재평가-외부. 완료 직후 중단 + 외부 변경 → source tree 는 완료 tree, 새 세대 검증에서 WORKER_SESSION_MISMATCH(새 요청 없음)"

# (이관 뒤 변경의 승인) 정지 안내가 바뀐 경로와 승인 값을 준다. 틀린 값·승인 뒤 또 바뀐 tree 는 받지 않고, 맞는 값이면 완료 unit 을 유지한 채 다음 unit 으로 간다
accept_value() { jq -r .detail .agent-work/run-state.json | sed -n 's/.*다시 묻는다): \([0-9a-f]\{64\}\).*/\1/p'; }
n_accept="$(accept_value)"
[ -n "$n_accept" ] && jq -r .detail .agent-work/run-state.json | grep -q 'src/u02.txt' || fail "N-이관승인: 안내에 바뀐 경로나 승인 값이 없음: $(jq -r .detail .agent-work/run-state.json)"
printf '%064d\n' 0 > .agent-work/worker-handoff.accept
run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && [ "$(req_count)" = "$n" ] || fail "N-이관승인: 틀린 값을 받아들임 (rc $RC, $(reason))"
printf '%s\n' "$n_accept" > .agent-work/worker-handoff.accept; echo "another edit" >> src/u02.txt
run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && [ "$(req_count)" = "$n" ] || fail "N-이관승인: 승인 뒤 또 바뀐 tree 를 받아들임 (rc $RC, $(reason))"
n_done="$(cat .agent-work/units/01-intake/done.json)"
accept_value > .agent-work/worker-handoff.accept
run; expect_req 02-drop worker NEW "N-이관승인"
[ "$(cat .agent-work/units/01-intake/done.json)" = "$n_done" ] && [ ! -e .agent-work/worker-handoff.accept ] \
  && jq -e '.generation == 2 and (.handoff_accepts | length) == 1' .agent-work/worker-session.json >/dev/null || fail "N-이관승인: 완료 unit·저널의 승인 기록이 다름: $(cat .agent-work/worker-session.json)"
pass "N-이관승인. 이관 뒤 변경 → 바뀐 경로와 승인 값 안내, 틀린 값·그 뒤의 변경은 거부, 맞는 값이면 완료 unit 을 유지하고 다음 unit 의 새 세션으로 간다"

# (경계 재평가 — 신뢰할 완료 tree 없음) 완료 tree 증거가 없는 체크포인트(이전 형식) + 저널 뒤처짐 → 교체하지 않고 같은 Agent RESUME
n_recheck_setup "N-재평가-증거없음"
n_interrupted_after_done
rm -f .agent-work/units/01-intake/done-tree.json
n_snapshot
run; n_kept "N-재평가-증거없음"
cmp -s "$N_LEDGER" "$TMP/ledger.snap" && [ ! -e "$N_LEDGER.gen1" ] && [ "$(jq -r '.generation' .agent-work/worker-session.json)" = 1 ] \
  || fail "N-재평가-증거없음: 완료 tree 증거 없이 원장이 은퇴하거나 세대가 바뀜"
grep -qF '완료 시점 tree 증거(units/01-intake/done-tree.json 또는 저널의 완료 기록)가 없다 — 자동 교체하지 않고 세션을 유지한다' "$TMP/run.log" || fail "N-재평가-증거없음: 교체 보류 로그가 없음"
pass "N-재평가-증거없음. 완료 tree 증거·저널 완료 기록 둘 다 없음 → 자동 교체 없이 같은 Agent RESUME"

# (경계 재평가 — 이전 형식 체크포인트 + 저널 일치) 완료 tree 증거가 없어도 저널이 unit 01 의 완료를 기록했으면 그 tree 로 교체
n_recheck_setup "N-재평가-저널"
rm -f .agent-work/units/01-intake/done-tree.json
run; expect_req 02-drop worker NEW "N-재평가-저널"
n_rotated "N-재평가-저널"
jq -e --arg t "$n_tree" '.source_tree == $t' .agent-work/worker-handoff.json >/dev/null || fail "N-재평가-저널: handoff source_tree 가 저널의 완료 tree 가 아님"
pass "N-재평가-저널. 완료 tree 증거 없음 + 저널 완료 기록 → 저널 tree 로 교체"

# (경계 재평가 — 부모 세션 변경) 교체 조건을 충족해도 기존 원장의 부모 세션 검사를 먼저 한다 → WORKER_SESSION_MISMATCH, 원장·저널 불변
n_recheck_setup "N-재평가-세션"
n_snapshot
RC=0; CLAUDE_CODE_SESSION_ID=sess-other bash "$RUN" > "$TMP/run.log" 2>&1 || RC=$?
[ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] || fail "N-재평가-세션: 다른 메인 세션에서 멈추지 않음 (rc $RC, $(reason))"
n_untouched "N-재평가-세션"
pass "N-재평가-세션. 부모 세션 변경 + 교체 조건 충족 → 교체 전에 WORKER_SESSION_MISMATCH, 원장·저널 불변·새 요청 없음"

# (경계 재평가 — 세션 계약 변경) 워커 프롬프트가 바뀐 채 교체 조건 충족 → 교체 전에 WORKER_SESSION_MISMATCH, 원장·저널 불변
n_recheck_setup "N-재평가-계약"
n_snapshot
N_PROMPT="$TMP/repo/.claude/skills/feature/prompts/worker-unit.md"; cp "$N_PROMPT" "$TMP/worker-unit.md.orig"
printf '\n(changed worker contract)\n' >> "$N_PROMPT"
run; cp "$TMP/worker-unit.md.orig" "$N_PROMPT"
[ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && grep -qF '워커 규칙·프롬프트 계약 지문' "$TMP/run.log" \
  || fail "N-재평가-계약: 계약 변경으로 멈추지 않음 (rc $RC, $(reason))"
n_untouched "N-재평가-계약"
pass "N-재평가-계약. 세션 계약 변경 + 교체 조건 충족 → 교체 전에 WORKER_SESSION_MISMATCH, 원장·저널 불변·새 요청 없음"
# 공통 재사용 지시와 턴별 역할 지시 모두 워커 세션 계약에 속한다.
for n_role in worker-unit-fix.md worker-reuse.md; do
  n_recheck_setup "N-재평가-$n_role"
  n_snapshot
  N_ROLE="$TMP/repo/.claude/skills/feature/prompts/role-rules/$n_role"
  cp "$N_ROLE" "$TMP/$n_role.orig"
  printf '\n(changed role rules)\n' >> "$N_ROLE"
  run; cp "$TMP/$n_role.orig" "$N_ROLE"
  [ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && grep -qF '워커 규칙·프롬프트 계약 지문' "$TMP/run.log" \
    || fail "N-재평가-$n_role: 지시 변경으로 멈추지 않음 (rc $RC, $(reason))"
  n_untouched "N-재평가-$n_role"
done
pass "N-재평가-역할지시. 공통 또는 턴별 지시 변경 → 세션 계약 지문이 바뀌어 WORKER_SESSION_MISMATCH"

# (경계 재평가 — 원장 상세 불일치) 부모 세션은 같고 원장의 project_root·agent 정의 해시·형식 버전 중 하나가 현재 전제와 다름 + 교체 조건 충족
# → 요청 발행과 같은 원장 검사로 교체 전에 WORKER_SESSION_MISMATCH, 원장·저널 불변·새 요청 없음
for n_f in '.project_root = "/elsewhere"' '.agent_definition_sha256 = "0000"' '.version = 99'; do
  n_recheck_setup "N-재평가-원장($n_f)"
  jq "$n_f" "$N_LEDGER" > "$TMP/ledger.t" && cp "$TMP/ledger.t" "$N_LEDGER"
  n_snapshot
  run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] || fail "N-재평가-원장($n_f): 원장 불일치로 멈추지 않음 (rc $RC, $(reason))"
  n_untouched "N-재평가-원장($n_f)"
done
grep -qF 'native 세션 원장이 깨졌거나 key/role 이 다름' "$TMP/run.log" || fail "N-재평가-원장: 형식 불일치 사유가 요청 발행과 같은 검사의 문구가 아님"
pass "N-재평가-원장. 원장 project_root·agent 정의 해시·형식 버전 불일치 + 교체 조건 충족 → 교체 전에 WORKER_SESSION_MISMATCH, 원장·저널 불변·새 요청 없음"

smoke_case_done n-recheck; fi
if smoke_case n-final; then
# (정상 완료 경계 — 원장 상세 불일치) unit 02 를 같은 Agent 로 850000 까지 쓰고, 그 결과를 받는 재실행 pass 의 targeted test 가 원장 project_root 를 바꾼다
# (테스트 픽스처 — 수용과 완료 사이의 원장 변조. 자연 흐름에서는 수용 검사가 막는다) → 완료 경계의 교체가 원장을 은퇴시키기 전에 WORKER_SESSION_MISMATCH.
# 원장(변조된 그대로)·저널 세대·handoff 불변, unit 03 요청 없음. 저널의 완료 기록(last_completed_*)은 교체 판단 전에 쓰이므로 비교에서 뺀다.
reset_tree
run; expect_req 01-intake worker NEW "N-완료-원장/01"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "N-완료-원장: unit01 dispatch 실패"
run; expect_req 02-drop worker RESUME "N-완료-원장/02"
SIM_USAGE_1="$N_BIG" SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "N-완료-원장: unit02 dispatch 실패"
printf '%s\n' "jq '.project_root = \"/tampered\"' \"$TMP/repo/$N_LEDGER\" > \"$TMP/ledger.t2\" && cp \"$TMP/ledger.t2\" \"$TMP/repo/$N_LEDGER\"" > "$MOCK_STATE/tamper-02.sh"
jq -S 'del(.last_completed_unit_id, .last_completed_tree)' .agent-work/worker-session.json > "$TMP/journal.snap"; n="$(req_count)"
run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && grep -qF 'SESSION_LEDGER_MISMATCH' "$TMP/run.log" \
  || fail "N-완료-원장: 완료 경계에서 원장 불일치로 멈추지 않음 (rc $RC, $(reason))"
[ -f .agent-work/units/02-drop/done.json ] && [ "$(jq -r '.project_root' "$N_LEDGER")" = /tampered ] && [ ! -e "$N_LEDGER.gen1" ] && [ ! -e .agent-work/worker-handoff.json ] \
  && [ "$(jq -S 'del(.last_completed_unit_id, .last_completed_tree)' .agent-work/worker-session.json)" = "$(cat "$TMP/journal.snap")" ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] \
  || fail "N-완료-원장: 원장 은퇴·저널 세대 갱신·handoff·새 요청 중 하나가 생김 (요청 $(req_count)개)"
pass "N-완료-원장. 정상 완료 경계의 교체 직전 원장 불일치(픽스처) → WORKER_SESSION_MISMATCH, 원장·저널 세대·handoff 불변, 새 요청 없음"

# (native 재실행 pass — 다른 메인 세션) unit 02 결과(850000)가 준비된 뒤 다른 메인 세션에서 재실행 → 수용 단계가 NATIVE_OWNER_SESSION_MISMATCH 로 불수용.
# 완료·교체까지 가지 않는다(부모 세션 검사 우회 없음): 원장·저널 불변, unit 02 완료 체크포인트·handoff·새 요청 없음
reset_tree
run; expect_req 01-intake worker NEW "N-재실행-세션/01"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "N-재실행-세션: unit01 dispatch 실패"
run; expect_req 02-drop worker RESUME "N-재실행-세션/02"
SIM_USAGE_1="$N_BIG" SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "N-재실행-세션: unit02 dispatch 실패"
n_snapshot; n="$(req_count)"
RC=0; CLAUDE_CODE_SESSION_ID=sess-other bash "$RUN" > "$TMP/run.log" 2>&1 || RC=$?
[ "$RC" = 2 ] && [ "$(reason)" = NATIVE_RESULT_REJECTED ] && grep -qF 'NATIVE_OWNER_SESSION_MISMATCH' "$TMP/run.log" \
  || fail "N-재실행-세션: 다른 메인 세션의 재실행 pass 가 불수용되지 않음 (rc $RC, $(reason))"
cmp -s "$N_LEDGER" "$TMP/ledger.snap" && cmp -s .agent-work/worker-session.json "$TMP/journal.snap" && [ ! -e "$N_LEDGER.gen1" ] && [ ! -e .agent-work/worker-handoff.json ] \
  && [ ! -e .agent-work/units/02-drop/done.json ] && [ "$(req_count)" = "$n" ] \
  || fail "N-재실행-세션: 불수용인데 원장·저널이 바뀌었거나 완료·교체·새 요청이 생김"
pass "N-재실행-세션. 다른 메인 세션의 native 재실행 pass → 수용 전 NATIVE_OWNER_SESSION_MISMATCH, 완료·교체 없음(원장·저널 불변, 새 요청 없음)"

# (마지막 unit) unit 01·02 는 낮게, unit 03 은 850000 → unit 03 뒤에는 교체하지 않고 로그만, 첫 후속 경계(verify-fix)에서 교체 — verify worker-fix 는 NEW(v2 handoff)
reset_tree; touch "$MOCK_STATE/fail-full"
run; expect_req 01-intake worker NEW "N-마지막/01"
SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "N-마지막: unit01 dispatch 실패"; n_agent="$SIM_LAST_AGENT"
run; expect_req 02-drop worker RESUME "N-마지막/02"
SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "N-마지막: unit02 dispatch 실패"
run; expect_req 03-reassign worker RESUME "N-마지막/03"
SIM_USAGE_1="$N_BIG" SIM_SIDE='echo "worker 03" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "N-마지막: unit03 dispatch 실패"
run; expect_req verify-fix worker NEW "N-마지막/verify-fix"
jq -e '.version == 2 and .generation == 2 and .last_completed_unit == "03-reassign" and .next_site == "verify-fix"' .agent-work/worker-handoff.json >/dev/null 2>&1 \
  || fail "N-마지막: 첫 후속 경계에서 v2 handoff 로 교체되지 않음: $(cat .agent-work/worker-handoff.json 2>/dev/null)"
grep -qF '다음 unit 이 없어 교체하지 않는다(마지막 unit 03-reassign)' "$TMP/run.log" || fail "N-마지막: 마지막 unit 로그가 없음"
pass "N-마지막. 마지막 unit 의 초과 → unit 경계에선 로그만, verify worker-fix 직전 후속 경계에서 교체(NEW, v2 handoff)"

# (handoff 변조) 절대 상한 교체 뒤 unit 02 요청을 치우고 handoff 를 깨뜨린다 → 검증 없는 fresh Agent 금지
SIM_USAGE_1="$N_BIG" n_unit01; run; expect_req 02-drop worker NEW "N-변조"
discard; n="$(req_count)"; echo '{}' > .agent-work/worker-handoff.json
run; [ "$RC" = 2 ] && [ "$(reason)" = WORKER_SESSION_MISMATCH ] && [ "$(req_count)" = "$n" ] && [ ! -e "$ND/pending.json" ] \
  || fail "N-변조: 변조된 handoff 로 fresh Agent 요청이 나감 (rc $RC, $(reason), 요청 $(req_count)개)"
pass "N-변조. 절대 상한 교체 뒤 변조된 handoff → WORKER_SESSION_MISMATCH, 새 요청 없음"

# (전체 비활성) T=0 → 판단 전체를 하지 않는다(850000 이어도 유지, 보류 로그 없음)
export WORKER_SESSION_ROTATE_INPUT_TOKENS=0
SIM_USAGE_1="$N_BIG" n_unit01; run; n_kept "N-비활성"
unset WORKER_SESSION_ROTATE_INPUT_TOKENS
pass "N-비활성. WORKER_SESSION_ROTATE_INPUT_TOKENS=0 → 교체 판단 없음"

# (상한만 끔) C=0, T 기본 → 850000 은 유지
export WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=0
SIM_USAGE_1="$N_BIG" n_unit01; run; n_kept "N-상한끔"
unset WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS
pass "N-상한끔. WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=0 → 상한만 꺼지고 고정 임계치 미만이라 유지"

# (설정 형식 오류) 새 피처의 첫 실행에서 상한이 정수가 아님 → 워커 호출 0회(native 요청 없음)로 env_error. T=0 과 함께여도 같다
for n_t in "" 0; do
  reset_tree
  if [ -n "$n_t" ]; then export WORKER_SESSION_ROTATE_INPUT_TOKENS="$n_t"; fi
  WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=abc run
  [ "$RC" != 0 ] && [ "$RC" != 42 ] && grep -qF "WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS 가 정수가 아님: 'abc'" "$TMP/run.log" && [ "$(req_count)" = 0 ] \
    || fail "N-형식(T='$n_t'): 정수가 아닌 상한으로 env_error 가 아니거나 워커 요청이 나감 (rc $RC, 요청 $(req_count)개)"
  unset WORKER_SESSION_ROTATE_INPUT_TOKENS
done
pass "N-형식. 정수가 아닌 WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS → 첫 워커 호출 전 env_error(요청 0개), T=0 이어도 같음"

# (보고서) unit 01 에서 절대 상한 교체 → unit 02·03 은 새 Agent(세대 2) → DONE: worker_sessions 가 세대별 호출·peak·교체 기록을 담는다
SIM_USAGE_1="$N_BIG" n_unit01; run; expect_req 02-drop worker NEW "N-보고서/02"
SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "N-보고서: unit02 dispatch 실패"
run; expect_req 03-reassign worker RESUME "N-보고서/03"
SIM_SIDE='echo "worker 03" >> src/u03.txt' sim_agent "$DONE_JSON" || fail "N-보고서: unit03 dispatch 실패"
run; [ "$RC" = 0 ] && [ "$(status)" = DONE ] || fail "N-보고서: DONE 이 아님 (rc $RC, $(status) / $(reason))"
jq -e '.version == 4 and ([.worker_sessions.generations[] | [.generation, .invocations]] == [[1,1],[2,2]]) and .worker_sessions.generations[0].context_peak_max == 850000
  and (.worker_sessions.rotations | length == 1 and .[0].reasons == ["native_absolute_cap"])' .agent-work/post-run-report.json >/dev/null \
  || fail "N-보고서: worker_sessions 의 세대별 지표·교체 기록이 맞지 않음: $(jq -c '.worker_sessions' .agent-work/post-run-report.json)"
pass "N-보고서. 교체가 있는 DONE → post-run-report worker_sessions 에 세대 1·2(호출 1·2건), 세대 1 peak 850000, rotations 1건"
smoke_case_done n-final; fi

if smoke_case c14; then
# ================= C14. 비용 기반 교체(WORKER_SESSION_ROTATE_POLICY=cost) =================
# 임계치·상한은 걸리지 않게 두고(T 아주 큼·상한 끔) unit 01·02 를 같은 Agent 로 마친 뒤 unit 02 경계에서 비용 비교를 본다. 단가는 claude-opus-5-5(cache_read 0.2, 5분 쓰기 5).
# 첫 요청 상태(저널·계약 지문)는 정책 설정 없이 만든 스냅숏을 쓴다 — 정책을 cost·threshold 로 바꿔 이어 돌려도 세션 전제 불일치가 나지 않아야 한다.
C14_SPLIT='"speed":"standard","inference_geo":"global"'
c14_u() { # cache_read cache_write [split 0=없음]
  if [ "${3:-1}" = 1 ]; then printf '{"input_tokens":5,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s,"output_tokens":50,"cache_creation":{"ephemeral_5m_input_tokens":%s,"ephemeral_1h_input_tokens":0},%s}' "$1" "$2" "$2" "$C14_SPLIT"
  else printf '{"input_tokens":5,"cache_read_input_tokens":%s,"cache_creation_input_tokens":%s,"output_tokens":50}' "$1" "$2"; fi
}
c14_two_units() { # unit01-마지막-usage unit02-마지막-usage [split 0=없음]   — 첫 요청은 둘 다 F = 5 + 1000 + 105 = 1110
  unit01_requested "C14"
  SIM_USAGE_1="$(c14_u 1000 105 "${3:-1}")" SIM_USAGE_2="$1" SIM_SIDE='echo "worker 01" >> src/u01.txt' sim_agent "$DONE_JSON" || fail "C14: unit01 dispatch 실패"
  run; expect_req 02-drop worker RESUME "C14/02"
  SIM_USAGE_1="$(c14_u 1000 105 "${3:-1}")" SIM_USAGE_2="$2" SIM_SIDE='echo "worker 02" >> src/u02.txt' sim_agent "$DONE_JSON" || fail "C14: unit02 dispatch 실패"
  run
}
C14_DEC=.agent-work/worker-rotation-decisions.jsonl
c14_at02() { jq -sc 'map(select(.inputs.at == "02-drop")) | last' "$C14_DEC"; }   # unit 02 경계의 판단 행
export WORKER_SESSION_ROTATE_INPUT_TOKENS=999999999 WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS=0 WORKER_SESSION_ROTATE_POLICY=cost WORKER_SESSION_ROTATE_MIN_CALLS=2
# (교체) unit01 끝 1115 → E 5, unit02 끝 C 500015 → R_min 1 × (500015 − 1110 − 5) × 0.2 > (1110 + 5) × (5 − 0.2) × 1.5 → 다음 unit 부터 새 세션
c14_two_units "$(c14_u 1100 10)" "$(c14_u 500000 10)"
expect_req 03-reassign worker NEW "C14-교체"
n_rotated "C14-교체"
jq -e '.rotations | length == 1 and .[0].reasons == ["cost"] and .[0].next_unit == "03-reassign" and .[0].cost_decision.rotate == true
  and .[0].cost_decision.inputs.C == 500015' .agent-work/worker-session.json >/dev/null || fail "C14-교체: rotations 기록이 비용 교체가 아님: $(jq -c '.rotations' .agent-work/worker-session.json)"
# 경계 판단(완료 직후·다음 unit 시작 전 재평가)마다 한 행 — unit 01 경계는 모두 유지, unit 02 경계는 교체
jq -se '(map(select(.inputs.at == "01-intake")) | length >= 1 and all(.policy == "cost" and .outcome == "keep" and (.reason | startswith("too_few_calls"))))
  and (map(select(.inputs.at == "02-drop")) | length == 1)' "$C14_DEC" >/dev/null || fail "C14-교체: 경계별 판단 행이 다름: $(cat "$C14_DEC")"
c14_at02 | jq -e '.policy == "cost" and .outcome == "rotate" and (.reason | startswith("cost")) and .inputs.C == 500015 and .inputs.p_read == 0.2 and ((.inputs.p_write - 5) | fabs) < 0.000001
  and .ranges.F == {min:1110, max:1110} and .ranges.E == {min:5, max:5} and .ranges.R == {min:1, max:1} and .inputs.calls_in_generation == 2
  and .keep_estimate > .rotate_estimate and (.assumptions | length) > 0' >/dev/null || fail "C14-교체: 판단 행의 입력·범위·추정이 다름: $(c14_at02)"
n_row 01-intake | jq -e '.context_first_turn == 1110' >/dev/null || fail "C14-교체: usage 행에 context_first_turn(첫 본 모델 호출)이 없음: $(n_row 01-intake)"
grep -qF '비용 비교(WORKER_SESSION_ROTATE_POLICY=cost, generation 1)' "$TMP/run.log" || fail "C14-교체: 교체 근거 로그가 비용 비교가 아님"
c14_fp="$(jq -r '.contract_fingerprint' .agent-work/worker-session.json)"
pass "C14-교체. 큰 C·작은 F·E → 비용 교체(rotations.reasons [cost] + cost_decision), 경계마다 판단 행(입력·F·E·R 범위·유지/교체 추정)"

# (큰 재탐색 E) 같은 C·F, unit01 끝 499015 → E 497905 → 유지(C − F_max − E_max 가 작다)
c14_two_units "$(c14_u 499000 10)" "$(c14_u 500000 10)"
expect_req 03-reassign worker RESUME "C14-큰E"
[ ! -e .agent-work/worker-handoff.json ] && c14_at02 | jq -e '.outcome == "keep" and (.reason | startswith("keep")) and .ranges.E.max == 497905 and .keep_estimate < .rotate_estimate' >/dev/null \
  || fail "C14-큰E: 큰 재탐색에서 교체됐거나 판단 행이 다름: $(c14_at02)"
pass "C14-큰E. 같은 C·F 라도 관측 재탐색 E 가 크면 유지(사유 keep)"

# (호출 수 부족) 기본 WORKER_SESSION_ROTATE_MIN_CALLS 3 — 세대 호출 2건 → 유지
WORKER_SESSION_ROTATE_MIN_CALLS=3 c14_two_units "$(c14_u 1100 10)" "$(c14_u 500000 10)"
expect_req 03-reassign worker RESUME "C14-호출부족"
[ ! -e .agent-work/worker-handoff.json ] && c14_at02 | jq -e '.outcome == "keep" and (.reason | startswith("too_few_calls"))' >/dev/null \
  || fail "C14-호출부족: 호출 수가 적은데 교체됐거나 사유가 다름: $(c14_at02)"
pass "C14-호출부족. 세대 호출 < MIN_CALLS → 유지(too_few_calls)"

# (분할 없음) 캐시 쓰기 5분/1시간 분할이 없는 usage → 추정 행이 없어 p_write 를 모른다 → 유지(missing split)
c14_two_units "$(c14_u 1100 10 0)" "$(c14_u 500000 10 0)" 0
expect_req 03-reassign worker RESUME "C14-분할없음"
[ ! -e .agent-work/worker-handoff.json ] && c14_at02 | jq -e '.outcome == "keep" and (.inputs.missing | index("split")) != null and .keep_estimate == null' >/dev/null \
  || fail "C14-분할없음: 분할을 모르는데 교체됐거나 missing 이 다름: $(c14_at02)"
pass "C14-분할없음. 캐시 쓰기 분할 미관측 → 임계치 결과(유지), missing [split]"

# (정책 전환) 같은 입력을 threshold 로 → 유지, 판단 행 없음. 계약 지문은 전환 전후로 같고, 지문 계산은 정책 키를 읽지 않는다
WORKER_SESSION_ROTATE_POLICY=threshold c14_two_units "$(c14_u 1100 10)" "$(c14_u 500000 10)"
expect_req 03-reassign worker RESUME "C14-threshold"
[ ! -e .agent-work/worker-handoff.json ] && [ ! -e "$C14_DEC" ] && [ "$(jq -r '.contract_fingerprint' .agent-work/worker-session.json)" = "$c14_fp" ] \
  || fail "C14-threshold: threshold 정책에서 교체·판단 행이 생겼거나 계약 지문이 달라짐"
! sed -n '/^worker_contract_fingerprint()/,/^}/p' "$TMP/repo/.claude/skills/feature/scripts/worker-session.sh" | grep -q 'ROTATE_' \
  || fail "C14-threshold: worker_contract_fingerprint 가 교체 설정을 읽음"
pass "C14-threshold. 정책 threshold → 종전 동작(유지·판단 행 없음), 정책 전환 전후 계약 지문 동일"

# (임계치 우선) 비용 정책이어도 절대 상한이 먼저 걸리면 종전 교체 그대로, 비용 판단은 하지 않는다
unset WORKER_NATIVE_ROTATE_MAX_CONTEXT_TOKENS
SIM_USAGE_1="$N_BIG" n_unit01; run; expect_req 02-drop worker NEW "C14-임계치"
n_rotated "C14-임계치"
jq -e '.rotations[0].reasons == ["native_absolute_cap"] and (.rotations[0] | has("cost_decision") | not)' .agent-work/worker-session.json >/dev/null && [ ! -e "$C14_DEC" ] \
  || fail "C14-임계치: 임계치 교체가 그대로가 아니거나 비용 판단이 돌았음: $(jq -c '.rotations' .agent-work/worker-session.json)"
pass "C14-임계치. 고정 임계치·상한이 먼저 걸리면 종전 교체(rotations [native_absolute_cap]), 비용 판단 없음"

# (가격표 없는 모델·F·E·R 누락) 판단 함수를 usage 픽스처로 직접 본다(모델 0회). unit a·b 완료, c 남음 — unit 목록·완료 판정만 픽스처 함수로 둔다
c14_direct() { # usage.jsonl 내용 → 판단 JSON
  local d="$TMP/c14-direct"; mkdir -p "$d"; printf '%s\n' "$1" > "$d/usage.jsonl"
  ( cd "$TMP/repo" && source "$LOADER" && source "$TMP/repo/.claude/skills/feature/scripts/worker-session.sh" && WORK_DIR="$d" \
    && unit_ids() { echo a b c; } && unit_done_valid() { [ "$1" != c ]; } && WORKER_SESSION_ROTATE_MIN_CALLS=1 worker_rotation_cost_decision b 1 )
}
c14_r() { # model unit context_first_turn context_last_turn
  jq -nc --arg m "$1" --arg u "$2" --argjson f "$3" --argjson l "$4" '{role:"WORKER", backend:"claude_native", worker_generation:1, model:$m, unit_id:$u, invocation_id:("i-" + $u + ($l|tostring)),
    context_first_turn:$f, context_last_turn:$l, input_uncached:5, cache_read:1000, cache_write:100, output:50, estimated_cost_usd:((5*4 + 1000*0.2 + 100*5 + 50*20) / 1000000)}'
}
r="$(c14_direct "$(c14_r claude-opus-5-5 a 1110 1115; c14_r claude-opus-5-5 b null 500015)")"
jq -e '.rotate == true and .inputs.missing == []' <<< "$r" >/dev/null || fail "C14-직접: 기준 픽스처가 교체가 아님: $r"
r="$(c14_direct "$(c14_r claude-unknown-1 a 1110 1115; c14_r claude-unknown-1 b null 500015)")"
jq -e '.rotate == false and (.inputs.missing | index("price")) != null and .inputs.pricing_basis == null' <<< "$r" >/dev/null || fail "C14-직접: 가격표 없는 모델이 missing price 가 아님: $r"
r="$(c14_direct "$(c14_r claude-opus-5-5 a null 1115; c14_r claude-opus-5-5 b null 500015)")"
jq -e '.rotate == false and (.inputs.missing | index("F")) != null and (.inputs.missing | index("E")) != null' <<< "$r" >/dev/null || fail "C14-직접: F 누락이 missing F·E 가 아님: $r"
r="$(c14_direct "$(c14_r claude-opus-5-5 x 1110 1115; c14_r claude-opus-5-5 y null 500015)")"
jq -e '.rotate == false and (.inputs.missing | index("R")) != null and (.inputs.missing | index("E")) != null' <<< "$r" >/dev/null || fail "C14-직접: 완료 unit 호출이 없는데 missing R·E 가 아님: $r"
unset WORKER_SESSION_ROTATE_INPUT_TOKENS WORKER_SESSION_ROTATE_POLICY WORKER_SESSION_ROTATE_MIN_CALLS
pass "C14-직접. 가격표 없는 모델·F·E·R 누락 → 교체 안 함(missing 사유), 기준 픽스처는 교체"

# (막힌 교체 기록) 비용 판단이 교체인데 뒤 검사(다음 unit 없음·완료 tree 없음·원장 게이트)가 막으면 그 경계의 행은 keep 과 막힌 사유다 — rotate 행은 세대를 올린 뒤에만
c14_log_dir="$TMP/c14-log"; mkdir -p "$c14_log_dir"
( cd "$TMP/repo" && source "$LOADER" && source "$TMP/repo/.claude/skills/feature/scripts/worker-session.sh" && WORK_DIR="$c14_log_dir" \
  && worker_rotation_cost_log '{"rotate":true,"reason":"cost — 유지 예상 비용이 더 크다","inputs":{"at":"c"}}' keep "rotation_prevented: no next unit" ) \
  || fail "C14-막힘: 기록 함수 실패"
jq -se 'length == 1 and (.[0] | .policy == "cost" and .outcome == "keep" and .reason == "rotation_prevented: no next unit"
  and (.decision_reason | startswith("cost")) and .rotate == true)' "$c14_log_dir/worker-rotation-decisions.jsonl" >/dev/null \
  || fail "C14-막힘: 막힌 교체의 판단 행이 keep·막힌 사유가 아님: $(cat "$c14_log_dir/worker-rotation-decisions.jsonl")"
! grep -n 'outcome: (if .rotate then "rotate"' "$TMP/repo/.claude/skills/feature/scripts/worker-session.sh" >/dev/null \
  || fail "C14-막힘: 비용 게이트가 아직 판단 시점에 rotate 행을 쓴다"
pass "C14-막힘. 비용 교체 판단이 뒤 검사로 막히면 keep(rotation_prevented 사유·판단 사유 보존), rotate 행은 세대 갱신 뒤에만"
smoke_case_done c14; fi

echo "[SMOKE OK] native worker rotation (E2·N·C14)"
