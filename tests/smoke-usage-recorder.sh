#!/usr/bin/env bash
# =============================================================
# 스모크: usage telemetry recorder — 픽스처만으로 기록 함수 검사. LLM CLI 호출 없음
# 파일 경로: tests/smoke-usage-recorder.sh
# 사용법: bash tests/run-smokes.sh smoke-usage-recorder
#   tests/embedded-install.sh 가 만든 프로젝트 사본에서 돈다. 공용 준비: tests/install-smoke-fixture.sh
# =============================================================
source "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/install-smoke-fixture.sh"

# ---------- 13. usage telemetry recorder — 픽스처만으로 함수 검사 (실제 LLM 호출 없음) ----------
# 한 행 = invocation 한 번. session 누적 delta 없음, label 은 unique key 아님, null 은 관측 불가(0 으로 위조 금지).
# 임시 config 는 소스 트리가 아니라 $SCRATCH 의 가짜 프로젝트에 둔다 — 중간 실패·병렬 실행에도 trap 이 정리한다
USAGE_DIR="$SCRATCH/usage-fixture"; mkdir -p "$USAGE_DIR/.agent-work" "$USAGE_DIR/.claude/hooks"
printf '# smoke\n' > "$USAGE_DIR/.claude/hooks/core_rules.md"
USAGE_LOADER="$(filled_skill_copy "$SRC_SKILL" "$USAGE_DIR/.claude/skills/feature")"
cat > "$USAGE_DIR/claude-a.json" <<'EOF'
{"session_id":"session-a","total_cost_usd":1.25,"num_turns":7,"duration_ms":12000,"duration_api_ms":10000,
 "usage":{"input_tokens":40,"output_tokens":500,"cache_read_input_tokens":1000,"cache_creation_input_tokens":200}}
EOF
cat > "$USAGE_DIR/claude-b.json" <<'EOF'
{"session_id":"session-b","total_cost_usd":0.5,"usage":{"input_tokens":10,"output_tokens":20,"cache_read_input_tokens":30,"cache_creation_input_tokens":40}}
EOF
printf '{"session_id":"session-c","result":"no usage here"}\n' > "$USAGE_DIR/claude-c.json"
cat > "$USAGE_DIR/claude-a2.json" <<'EOF'
{"session_id":"session-a","total_cost_usd":0.1,"num_turns":1,"usage":{"input_tokens":5,"output_tokens":6,"cache_read_input_tokens":7,"cache_creation_input_tokens":0}}
EOF
cat > "$USAGE_DIR/claude-g.json" <<'EOF'
{"session_id":"session-g","total_cost_usd":1.2914188,"num_turns":12,"usage":{"input_tokens":38,"output_tokens":14701,"cache_read_input_tokens":2509959,"cache_creation_input_tokens":158503}}
EOF
# codex --json 이벤트 JSONL: 다른 이벤트 사이에 turn.completed 두 개(합산, 선택 필드 생략은 0) / usage 없는 스트림 / 옛 plain "tokens used" 텍스트(더 이상 읽지 않음)
# / 깨진 줄 혼재(리뷰 1: 정상 turn 만 합산해 complete 로 적지 않는다 → unknown) / usage:{} (필수 필드 없음 → 0 이 아니라 unknown)
printf '%s\n' '{"type":"thread.started","thread_id":"t"}' '{"type":"turn.completed","usage":{"input_tokens":10000,"cached_input_tokens":6000,"cache_write_input_tokens":1000,"output_tokens":500,"reasoning_output_tokens":300}}' \
  '{"type":"item.completed","item":{"type":"agent_message"}}' '{"type":"turn.completed","usage":{"input_tokens":2000,"cached_input_tokens":345,"output_tokens":100}}' > "$USAGE_DIR/codex-f.jsonl"
printf '%s\n' '{"type":"thread.started"}' 'tokens used' '12,345' > "$USAGE_DIR/codex-none.jsonl"
printf '%s\n' '{"type":"thread.started","thread_id":"t"}' 'not json at all' '{"type":"turn.completed","usage":{"input_tokens":10000,"cached_input_tokens":6000,"cache_write_input_tokens":1000,"output_tokens":500}}' > "$USAGE_DIR/codex-corrupt.jsonl"
printf '%s\n' '{"type":"thread.started","thread_id":"t"}' '{"type":"turn.completed","usage":{"input_tokens":10000,"cached_input_tokens":6000,"cache_write_input_tokens":1000,"output_tokens":500}}' '{"type":"turn.completed","usage":{}}' > "$USAGE_DIR/codex-emptyusage.jsonl"
usage_run() { (cd "$USAGE_DIR" && source "$USAGE_LOADER" && "$@"); }
usage_last() { tail -1 "$USAGE_DIR/.agent-work/usage.jsonl" | jq -r "$1"; }
usage_rows() { wc -l < "$USAGE_DIR/.agent-work/usage.jsonl" | tr -d ' '; }
# A. 정상 result — 모든 필드 그대로, input_effective 파생
usage_run log_claude_usage lbl-a REVIEWER claude-sonnet-5 "$USAGE_DIR/claude-a.json" 2>"$USAGE_DIR/warn.log" || fail "usage A: recorder 실패"
[ "$(usage_rows)" = 1 ] || fail "usage A: 행 1개가 아님"
[ "$(usage_last '[.input_uncached,.cache_read,.cache_write,.output,.input_effective,.num_turns,.duration_ms,.duration_api_ms,.cost_usd,.session]|@csv')" = '40,1000,200,500,1240,7,12000,10000,1.25,"session-a"' ] \
  || fail "usage A: 필드 값 불일치: $(tail -1 "$USAGE_DIR/.agent-work/usage.jsonl")"
[ "$(usage_last '[.label,.role,.cli,.model,.source,.exit_code,.success]|@csv')" = '"lbl-a","REVIEWER","claude","claude-sonnet-5","claude-result",0,true' ] || fail "usage A: metadata 불일치"
usage_last '.invocation_id' | grep -Eq '^.{8,}$' || fail "usage A: invocation_id 없음"
usage_last 'has("in") or has("out")' | grep -q false || fail "usage A: legacy in/out 필드가 남아 있음"
# B. optional 진단 필드 없음 → 행 생성, null (0 아님)
usage_run log_claude_usage lbl-b VALIDATOR claude-sonnet-5 "$USAGE_DIR/claude-b.json" 2>>"$USAGE_DIR/warn.log" || fail "usage B: recorder 실패"
[ "$(usage_rows)" = 2 ] || fail "usage B: 행이 추가되지 않음"
[ "$(usage_last '[.num_turns,.duration_ms,.duration_api_ms]|map(.==null)|all')" = true ] || fail "usage B: optional 필드가 null 이 아님"
[ "$(usage_last '.input_effective')" = 80 ] || fail "usage B: input_effective 오류"
# C. usage 핵심 필드 없음 → WARN + unknown 행 1개(비용·토큰 null — 숨은 0건 금지, GOAL-6), 함수는 0 반환
usage_run log_claude_usage lbl-c VALIDATOR claude-sonnet-5 "$USAGE_DIR/claude-c.json" 2>"$USAGE_DIR/warn-c.log" || fail "usage C: 함수가 실패를 돌려줌"
grep -q '\[WARN\]' "$USAGE_DIR/warn-c.log" || fail "usage C: WARN 없음"
[ "$(usage_rows)" = 3 ] && [ "$(usage_last '[.cost_kind,.cost_usd,.input_uncached,.usage_observation_status,.usage_error]|@csv')" = '"unknown",,,"unavailable","USAGE_FIELDS_MISSING"' ] \
  || fail "usage C: usage 필드 없는 invocation 이 unknown 행 1개로 기록되지 않음: $(tail -1 "$USAGE_DIR/.agent-work/usage.jsonl")"
# D. 동일 session 두 invocation → 행 2개, 각각 fixture 값 그대로 (두 번째가 작아도 정상, delta 없음)
usage_run log_claude_usage lbl-d REVIEWER claude-sonnet-5 "$USAGE_DIR/claude-a2.json" 2>>"$USAGE_DIR/warn.log"
[ "$(jq -r 'select(.session=="session-a") | .cache_read' "$USAGE_DIR/.agent-work/usage.jsonl" | paste -sd, -)" = "1000,7" ] || fail "usage D: 같은 session 두 행이 invocation 값 그대로가 아님"
# E. 동일 label 재시도 → 두 행, invocation_id 상이
usage_run log_claude_usage lbl-a REVIEWER claude-sonnet-5 "$USAGE_DIR/claude-a.json" 2>>"$USAGE_DIR/warn.log"
[ "$(jq -r 'select(.label=="lbl-a") | .invocation_id' "$USAGE_DIR/.agent-work/usage.jsonl" | wc -l | tr -d ' ')" = 2 ] || fail "usage E: label 재시도 행이 2개가 아님"
[ "$(jq -r 'select(.label=="lbl-a") | .invocation_id' "$USAGE_DIR/.agent-work/usage.jsonl" | sort -u | wc -l | tr -d ' ')" = 2 ] || fail "usage E: invocation_id 가 같음"
# F. codex --json 이벤트 → turn.completed 합산(input_total 12000 = uncached 4655 + cache_read 6345 + cache_write 1000), reasoning 은 output 의 부분집합, 가격표 추정 비용
#    gpt-5.6-sol(v4 수식): uncached 4655*4.00 + cache_read 6345*0.40 + cache_write 1000*5.00(30분 캐시 쓰기 별도율) + output 600*20.00 (per 1M) = 0.038158
usage_run log_role_usage codex VALIDATOR gpt-5.6-sol lbl-f "$USAGE_DIR/codex-f.jsonl" 2>>"$USAGE_DIR/warn.log" || fail "usage F: recorder 실패"
[ "$(usage_last '[.cli,.tokens_total,.source,.role,.model,.num_turns]|@csv')" = '"codex",12600,"codex-events","VALIDATOR","gpt-5.6-sol",2' ] || fail "usage F: codex 행 불일치: $(tail -1 "$USAGE_DIR/.agent-work/usage.jsonl")"
[ "$(usage_last '[.input_uncached,.cache_read,.cache_write,.input_effective,.output,.reasoning_output]|@csv')" = '4655,6345,1000,12000,600,300' ] || fail "usage F: codex 토큰 매핑 불일치: $(tail -1 "$USAGE_DIR/.agent-work/usage.jsonl")"
[ "$(usage_last '[.cost_usd,.cost_kind,((.estimated_cost_usd*1000000)|round),.pricing_basis]|@csv')" = ',"estimated",38158,"openai-api-standard-2026-10-30"' ] || fail "usage F: codex 비용 필드 불일치: $(tail -1 "$USAGE_DIR/.agent-work/usage.jsonl")"
[ "$(usage_last '[.duration_ms,.duration_api_ms,.session]|map(.==null)|all')" = true ] || fail "usage F: 관측 불가 값이 null 이 아님"
usage_run log_codex_usage lbl-f2 VALIDATOR gpt-5.6-sol "$USAGE_DIR/codex-none.jsonl" 2>"$USAGE_DIR/warn-f.log" || fail "usage F: usage 이벤트 없는 스트림에서 함수 실패"
grep -q '\[WARN\]' "$USAGE_DIR/warn-f.log" || fail "usage F: usage 이벤트 없음 WARN 누락"
# 옛 plain "tokens used" 텍스트는 JSON 이 아니므로 CORRUPT 로 분류된다(읽지 않는다) — 어느 쪽이든 unknown 행 1개
[ "$(usage_rows)" = 7 ] && [ "$(usage_last '[.cost_kind,.tokens_total,.usage_observation_status,.usage_error]|@csv')" = '"unknown",,"unavailable","USAGE_EVENTS_CORRUPT"' ] \
  || fail "usage F: usage 이벤트 없는 스트림(옛 plain tokens used 포함)은 unknown 행 1개(비용·토큰 null)여야 함: $(tail -1 "$USAGE_DIR/.agent-work/usage.jsonl")"
# F2. 가격표에 없는 codex 모델 → estimated null / cost_kind unknown (추측 가격 없음)
usage_run log_codex_usage lbl-f3 WORKER gpt-unknown-x "$USAGE_DIR/codex-f.jsonl" 2>>"$USAGE_DIR/warn.log" || fail "usage F2: recorder 실패"
[ "$(usage_last '[.estimated_cost_usd,.cost_kind,.pricing_basis,.tokens_total]|@csv')" = ',"unknown",,12600' ] || fail "usage F2: unknown 모델 행 불일치: $(tail -1 "$USAGE_DIR/.agent-work/usage.jsonl")"
# F3 (리뷰 1). 깨진 줄 혼재 → 정상 turn 1개가 있어도 합산하지 않고 unknown(partial) / usage:{} → 필수 필드 없음이라 0 이 아니라 unknown(partial, 다른 turn 은 유효)
usage_run log_codex_usage lbl-f4 WORKER gpt-5.6-sol "$USAGE_DIR/codex-corrupt.jsonl" 2>"$USAGE_DIR/warn-f4.log" || fail "usage F3: corrupt 스트림에서 함수 실패"
grep -q 'JSON 으로 읽을 수 없는 줄 1 개' "$USAGE_DIR/warn-f4.log" || fail "usage F3: corrupt WARN 없음"
[ "$(usage_last '[.cost_kind,.estimated_cost_usd,.tokens_total,.num_turns,.usage_observation_status,.usage_error,.success]|@csv')" = '"unknown",,,,"partial","USAGE_EVENTS_CORRUPT",true' ] \
  || fail "usage F3: 깨진 줄 혼재 스트림이 과소 집계(complete)되거나 unknown 행이 아님: $(tail -1 "$USAGE_DIR/.agent-work/usage.jsonl")"
usage_run log_codex_usage lbl-f5 WORKER gpt-5.6-sol "$USAGE_DIR/codex-emptyusage.jsonl" 2>"$USAGE_DIR/warn-f5.log" || fail "usage F3: usage:{} 스트림에서 함수 실패"
[ "$(usage_last '[.cost_kind,.estimated_cost_usd,.tokens_total,.usage_observation_status,.usage_error]|@csv')" = '"unknown",,,"partial","USAGE_FIELDS_INCOMPLETE"' ] \
  || fail "usage F3: usage:{} 가 0 달러/estimated 로 기록됨: $(tail -1 "$USAGE_DIR/.agent-work/usage.jsonl")"
# G. effective input 회귀 + 실패 invocation 도 기록(exit_code/success)
usage_run log_role_usage claude REVIEWER claude-sonnet-5 impl-review-a01-round-01 "$USAGE_DIR/claude-g.json" 1 2>>"$USAGE_DIR/warn.log"
[ "$(usage_last '[.input_effective,.exit_code,.success]|@csv')" = '2668500,1,false' ] || fail "usage G: input_effective/exit_code 불일치"
# 파생 집계는 writer 밖 — legacy 행(in/out, v2 codex tokens_total 만 있는 행)도 함께 읽는다
printf '{"label":"legacy","session":"s","cost_usd":0.2,"in":3,"out":4,"cache_read":5,"cache_write":6}\n' >> "$USAGE_DIR/.agent-work/usage.jsonl"
printf '{"schema_version":2,"label":"legacy-codex","role":"WORKER","cli":"codex","model":"gpt-5.6-luna","session":null,"cost_usd":null,"input_uncached":null,"cache_read":null,"cache_write":null,"output":null,"input_effective":null,"tokens_total":777,"num_turns":null,"exit_code":0,"success":true,"source":"codex-log"}\n' >> "$USAGE_DIR/.agent-work/usage.jsonl"
# 행: A B C(unknown) D E(claude, cost 1.25+0.5+0.1+1.25) F(codex sol, est 0.038158) F-none(unknown) F2(codex unknown) F3×2(unknown) G(claude 1.2914188) legacy(0.2) legacy-codex(unknown)
[ "$(usage_run usage_summary | jq -r '[.invocations,.input_uncached,.output,.cost_unknown_invocations,.usage_unobserved_invocations]|@csv')" = "13,9446,16931,6,4" ] || fail "usage summary: 합계 불일치(unknown 행 C·F-none·F3 포함): $(usage_run usage_summary)"
# 비용은 provenance 별로 분리 — reported(claude 보고값 합) / estimated(codex 가격표 추정 합) / combined 는 둘의 합(추정치), cost_usd 는 reported 와 같은 옛 이름
usage_summary_json="$(usage_run usage_summary)"
[ "$(printf '%s' "$usage_summary_json" | jq -r '[((.reported_cost_usd*10000000)|round), ((.estimated_cost_usd*10000000)|round), ((.combined_cost_usd_estimate*10000000)|round), ((.cost_usd*10000000)|round), .reasoning_output]|@csv')" = "45914188,381580,46295768,45914188,600" ] \
  || fail "usage summary: reported/estimated/combined 비용 분리 불일치: $usage_summary_json"
# 집계 보강: num_turns/output/cache_read_per_turn(전체·그룹), by_label·by_session 으로 어느 호출·세션이 cache read 를 만드는지 본다.
# num_turns 의 뜻은 backend 마다 다르다(claude -p 보고 turn / codex turn.completed 수) — 전체 묶음은 claude_cli·codex_exec·unknown(cli 없는 legacy 행)이 섞여
# num_turns·cache_read_per_turn 이 null 이고, backend 별 합은 num_turns_by_backend(claude A7+D1+E7+G12=27, B·C 미관측 / codex F2+F2' 2=4, F-none·F3×2·legacy-codex 미관측)
[ "$(printf '%s' "$usage_summary_json" | jq -r '[.num_turns, .cache_read, .cache_read_per_turn, (.backends|join("+"))]|@csv')" = ',2524691,,"claude_cli+codex_exec+unknown"' ] \
  || fail "usage summary: 섞인 backend 의 num_turns/cache_read_per_turn 이 null 이 아님: $usage_summary_json"
[ "$(printf '%s' "$usage_summary_json" | jq -c '.num_turns_by_backend | map_values([.num_turns, .invocations, .num_turns_unobserved_invocations])')" = '{"claude_cli":[27,6,2],"codex_exec":[4,6,4],"unknown":[null,1,1]}' ] \
  || fail "usage summary: num_turns_by_backend 불일치: $usage_summary_json"
# 실패 = success false: C(결과 usage 판정 불가 행)·G(exit 1)
[ "$(printf '%s' "$usage_summary_json" | jq -r '[.scope, .main_orchestrator.status, (.main_orchestrator.reason|length > 0), .duplicate_usage_rows, .failed_invocations]|@csv')" = '"child_invocations","unobserved",true,0,2' ] \
  || fail "usage summary: 자식 호출 범위·메인 미관측·실패 건수(C·G) 불일치: $usage_summary_json"
[ "$(printf '%s' "$usage_summary_json" | jq -r '.by_label["lbl-a"] | [.invocations,.cache_read,.num_turns,(.cache_read_per_turn|floor)]|@csv')" = "2,2000,14,142" ] \
  || fail "usage summary: by_label(lbl-a) 불일치: $usage_summary_json"
[ "$(printf '%s' "$usage_summary_json" | jq -r '.by_session["session-a"] | [.invocations,.cache_read,.num_turns,.output]|@csv')" = "3,2007,15,1006" ] \
  || fail "usage summary: by_session(session-a) 불일치: $usage_summary_json"
[ "$(printf '%s' "$usage_summary_json" | jq -r '[.by_session["none"].invocations, .by_label["legacy-codex"].cache_read_per_turn, .by_label["legacy-codex"].cost_unknown_invocations]|@csv')" = "7,,1" ] \
  || fail "usage summary: num_turns 없는 그룹(legacy codex/session null)의 cache_read_per_turn 이 null 이 아님: $usage_summary_json"
[ "$(printf '%s' "$usage_summary_json" | jq -r '.by_role.REVIEWER | [.invocations,((.cost_usd*10000)|round),.cache_read,.num_turns]|@csv')" = "4,38914,2511966,27" ] \
  || fail "usage summary: by_role(REVIEWER) 불일치: $usage_summary_json"
# 멱등 묶음: 같은 invocation_id 행은 관측이 가장 완전한 행 하나만 센다(같으면 나중 행) — F 의 partial 사본(나중)은 complete 원본에 밀리고, A 의 같은 사본은 하나로 묶인다
cp "$USAGE_DIR/.agent-work/usage.jsonl" "$USAGE_DIR/usage-dup.jsonl"
jq -c 'select(.label=="lbl-f") | .usage_observation_status="partial" | .estimated_cost_usd=9' "$USAGE_DIR/.agent-work/usage.jsonl" >> "$USAGE_DIR/usage-dup.jsonl"
jq -c 'select(.label=="lbl-a")' "$USAGE_DIR/.agent-work/usage.jsonl" | head -1 >> "$USAGE_DIR/usage-dup.jsonl"
[ "$(usage_run usage_summary "$USAGE_DIR/usage-dup.jsonl" | jq -r '[.invocations, .duplicate_usage_rows, ((.estimated_cost_usd*10000000)|round), ((.reported_cost_usd*10000000)|round), .usage_unobserved_invocations]|@csv')" = "13,2,381580,45914188,4" ] \
  || fail "usage summary: 같은 invocation_id 중복 행이 한 번만 집계되지 않음: $(usage_run usage_summary "$USAGE_DIR/usage-dup.jsonl")"
echo "[OK] 13. usage telemetry recorder (A~G: 필드 명확화·optional null·핵심 필드 없음 WARN·session 무누적·label 재시도·codex --json 이벤트 합산·가격표 추정·unknown 모델·effective 회귀) + usage_summary reported/estimated/combined·by_label/by_session/cache_read_per_turn·섞인 backend num_turns null·num_turns_by_backend·자식 호출 범위·멱등 묶음"

echo ""
echo "smoke-usage-recorder 전부 통과"
