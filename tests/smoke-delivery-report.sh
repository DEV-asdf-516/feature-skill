#!/usr/bin/env bash
# =============================================================
# 스모크: 사후 보고서의 역할별 도구 출력 요약 — scripts/post-run-report.sh 의 _prr_tool_output (DEC-013) · 기준선 고지 옮기기 _prr_baseline_notice (DEC-008)
# 모델·러너 호출 0회 — 임시 디렉터리의 가짜 Agent 전사와 usage 행만 쓴다.
# 사용법: bash tests/smoke-delivery-report.sh   (어디서든 실행 가능)
#
#   T1. native 행 두 개가 같은 전사를 가리키면 한 번만 센다 / 도구별·Bash 첫 낱말별 바이트(앞의 'cd <dir> &&' 제외) / 같은 파일 Read 두 번 → read_repeats 1
#   T2. 읽을 수 없는 전사는 transcripts_unavailable 로 세고 합계에 0 으로 넣지 않는다 — 그 역할의 전사가 모두 없으면 합계 null
#   T3. native 전사가 아닌 행(codex 등)은 대상이 아니다
#   T4. 빈 전사·JSON 객체 줄이 하나도 없는 전사는 transcripts_unavailable(0 으로 집계하지 않음), 일부 줄만 깨진 전사는 transcripts_partial
#   T5. 기준선 고지(baseline-notice.json)는 다시 판정하지 않고 그대로 옮긴다(꺼짐·환경 키 변경의 미검사 이유 포함) — 없거나 읽을 수 없으면 '확인할 수 없음'(검사했다고 적지 않는다)
# =============================================================
set -u
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/smoke-delivery-report-XXXXXX")"
trap 'rm -rf "$TMP"' EXIT
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
pass() { echo "[PASS] $*"; }

mk_use() { jq -nc --arg id "$1" --arg name "$2" --argjson input "$3" '{message:{content:[{type:"tool_use", id:$id, name:$name, input:$input}]}}'; }
mk_res() { jq -nc --arg id "$1" --arg c "$2" '{message:{content:[{type:"tool_result", tool_use_id:$id, content:$c}]}}'; }
{
  mk_use u1 Read '{"file_path":"/w/a.sh"}';   mk_res u1 "$(printf 'a%.0s' $(seq 1 100))"
  mk_use u2 Read '{"file_path":"/w/a.sh"}';   mk_res u2 "$(printf 'b%.0s' $(seq 1 50))"
  mk_use u3 Bash '{"command":"cd /w && sed -n 1,5p a.sh"}'; mk_res u3 "$(printf 'c%.0s' $(seq 1 30))"
  mk_use u4 Bash '{"command":"grep -n x a.sh"}'; mk_res u4 "$(printf 'd%.0s' $(seq 1 20))"
  echo 'not json'
} > "$TMP/worker.jsonl"
{
  mk_use r1 Grep '{"pattern":"x"}'; mk_res r1 "$(printf 'e%.0s' $(seq 1 10))"
} > "$TMP/reviewer.jsonl"
ROWS="$(jq -nc --arg w "$TMP/worker.jsonl" --arg r "$TMP/reviewer.jsonl" --arg gone "$TMP/missing.jsonl" '[
  {role:"WORKER", source:"claude-native-transcript", raw_log:$w},
  {role:"WORKER", source:"claude-native-transcript", raw_log:$w},
  {role:"WORKER", source:"claude-native-transcript", raw_log:$gone},
  {role:"REVIEWER", source:"claude-native-transcript", raw_log:$r},
  {role:"FIXER", source:"claude-native-transcript", raw_log:$gone},
  {role:"VALIDATOR", source:"codex-app-server", raw_log:$r}]')"

out="$( WORK_DIR="$TMP/.agent-work"; source "$ROOT/.claude/skills/feature/scripts/post-run-report.sh" && _prr_tool_output "$ROWS" )" || fail "T1: _prr_tool_output 실패"
jq -e '.WORKER | .transcripts == 1 and .transcripts_partial == 1 and .transcripts_unavailable == 1 and .tool_result_bytes == 200
  and .by_tool == {"Read": 150, "Bash": 50} and .by_bash_command == {"sed": 30, "grep": 20} and .read_repeats == 1' <<< "$out" >/dev/null \
  || fail "T1: 워커 도구 출력 요약이 다름: $(jq -c .WORKER <<< "$out")"
pass "T1. 같은 전사 1회만 집계, 도구별·Bash 첫 낱말별 바이트(cd 접두 제외), 같은 파일 재읽기 1건"
jq -e '.FIXER | .transcripts == 0 and .transcripts_unavailable == 1 and .tool_result_bytes == null and .by_tool == null and .read_repeats == null' <<< "$out" >/dev/null \
  || fail "T2: 읽을 수 없는 전사만 있는 역할이 0 으로 채워짐: $(jq -c .FIXER <<< "$out")"
pass "T2. 읽을 수 없는 전사는 transcripts_unavailable — 합계는 null(0 아님)"
jq -e '(has("VALIDATOR") | not) and .REVIEWER.tool_result_bytes == 10 and .REVIEWER.by_tool == {"Grep": 10}' <<< "$out" >/dev/null \
  || fail "T3: native 전사가 아닌 행이 집계됨 또는 리뷰어 요약이 다름: $(jq -c . <<< "$out")"
pass "T3. native 전사가 아닌 행은 제외, 리뷰어도 같은 방식"
printf '' > "$TMP/empty.jsonl"
printf 'garbage line\n{broken\n42\n' > "$TMP/corrupt.jsonl"
ROWS4="$(jq -nc --arg e "$TMP/empty.jsonl" --arg c "$TMP/corrupt.jsonl" --arg r "$TMP/reviewer.jsonl" '[
  {role:"WORKER", source:"claude-native-transcript", raw_log:$e},
  {role:"WORKER", source:"claude-native-transcript", raw_log:$c},
  {role:"REVIEWER", source:"claude-native-transcript", raw_log:$c},
  {role:"REVIEWER", source:"claude-native-transcript", raw_log:$r}]')"
out="$( WORK_DIR="$TMP/.agent-work"; source "$ROOT/.claude/skills/feature/scripts/post-run-report.sh" && _prr_tool_output "$ROWS4" )" || fail "T4: _prr_tool_output 실패"
jq -e '.WORKER | .transcripts == 0 and .transcripts_unavailable == 2 and .tool_result_bytes == null and .by_tool == null' <<< "$out" >/dev/null \
  || fail "T4: 빈·손상 전사가 0 바이트 관측으로 집계됨: $(jq -c .WORKER <<< "$out")"
jq -e '.REVIEWER | .transcripts == 1 and .transcripts_partial == 0 and .transcripts_unavailable == 1 and .tool_result_bytes == 10' <<< "$out" >/dev/null \
  || fail "T4: 정상 전사와 손상 전사가 섞인 역할의 집계가 다름: $(jq -c .REVIEWER <<< "$out")"
pass "T4. 빈·손상 전사는 미관측(0 아님), 일부 줄만 깨진 전사는 부분 관측"
mkdir -p "$TMP/.agent-work"
notice() { ( WORK_DIR="$TMP/.agent-work"; source "$ROOT/.claude/skills/feature/scripts/post-run-report.sh" && _prr_baseline_notice ); }
jq -nc '{configured:false, status:null, phase:null, checked_at:null, commands:null, applicable:false, unchecked_reason:"BASELINE_CHECK=0 — 기준선 사전 검사가 꺼져 있다"}' > "$TMP/.agent-work/baseline-notice.json"
out="$(notice)" || fail "T5: _prr_baseline_notice 실패"
[ "$out" = "$(jq -c . "$TMP/.agent-work/baseline-notice.json")" ] || fail "T5: 꺼진 기준선 고지를 그대로 옮기지 않음: $out"
P_CMDS='{"test":{"command":"t","status":"PASS","cause":null,"exit_code":0},"lint":{"command":"l","status":"PASS","cause":null,"exit_code":0}}'
jq -nc --argjson c "$P_CMDS" '{configured:true, status:"PASS", phase:"WORKER_ENTRY", checked_at:"2026-12-17T10:00:00+0900", commands:$c, applicable:true,
  unchecked_reason:"환경 키(PATH 의 sha256)가 기준선 기록과 다르다(기록 aaaaaaaaaaaa, 현재 bbbbbbbbbbbb)", extra:"dropped"}' > "$TMP/.agent-work/baseline-notice.json"
out="$(notice)" || fail "T5: _prr_baseline_notice 실패(환경 키)"
jq -e --argjson c "$P_CMDS" '.applicable == true and .status == "PASS" and .commands == $c and (.unchecked_reason | startswith("환경 키")) and (has("extra") | not)
  and (keys == (["applicable","checked_at","commands","configured","phase","status","unchecked_reason"]))' <<< "$out" >/dev/null \
  || fail "T5: 환경 키가 바뀐 기준선 고지(적용 가능 + 미검사 이유)를 그대로 옮기지 않음: $out"
for bad in missing garbage array; do
  case "$bad" in missing) mv "$TMP/.agent-work/baseline-notice.json" "$TMP/notice.keep";; garbage) printf '{broken\n' > "$TMP/.agent-work/baseline-notice.json";; array) echo '[]' > "$TMP/.agent-work/baseline-notice.json";; esac
  out="$(notice)" || fail "T5: _prr_baseline_notice 실패($bad)"
  jq -e '.applicable == false and .status == null and .configured == null and (.unchecked_reason | test("없거나 읽을 수 없다"))' <<< "$out" >/dev/null \
    || fail "T5: $bad 고지를 '확인할 수 없음'으로 적지 않음: $out"
done
pass "T5. 기준선 고지는 그대로 옮긴다(꺼짐·환경 키 변경의 미검사 이유 유지), 없거나 읽을 수 없으면 확인할 수 없다고 적는다"
echo "smoke-delivery-report: T1–T5 통과"
