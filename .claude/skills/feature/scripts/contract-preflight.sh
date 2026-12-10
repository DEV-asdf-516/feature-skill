#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/contract-preflight.sh
# 프로젝트 계약 preflight(CONTRACT_PREFLIGHT_CMD — 선택) — 구조·소유권 검사를 통과한 stage IMPL 후보 계약을 수용하기 직전에 프로젝트 명령으로 한 번 검사한다
# fast-check.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
# 실행·타임아웃·읽기 전용 비교·기록은 공용 엔진 project_check_run 이 하고, 이 파일은 프로필과 결과 봉투의 해석만 갖는다.
# 봉투 밖의 것(언어·라이브러리·린터·생성 파일 규칙)은 해석하지 않는다. 명령과 결과의 계약은 config.sh 의 CONTRACT_PREFLIGHT_CMD 설명에 있다.
# =============================================================

contract_preflight_configured() { _check_cmd_set "${CONTRACT_PREFLIGHT_CMD:-}"; }

# 두 수용 함수(오케스트레이터 초안·디자이너 candidate)가 차단 진단이 없을 때, 수용 marker 를 쓰기 전에 부른다.
# FAIL 항목은 차단 진단으로 diagnostics-file 에 더한다. UNKNOWN 은 통과가 아니지만 수용한다 — 항목을 로그와 기록에 남긴다.
contract_preflight_gate() { # DESIGN|IMPL candidate.json diagnostics-file → 0 수용 가능 / 1 계약 위반 / 2 환경 오류 / 3 실행 오류(CONTRACT_GATE_DETAIL)
  [ "${CONTRACT_PREFLIGHT_PREVIEW:-0}" != 1 ] || return 0
  local candidate="$2" dir root base plan_fp sha rc=0
  if [ "$1" != IMPL ] || ! contract_preflight_configured; then
    echo "[$(date '+%F %T')] [contract-preflight] 생략(SKIPPED): $(if contract_preflight_configured; then echo "stage $1 계약"; else echo "CONTRACT_PREFLIGHT_CMD 미설정"; fi) — 실행하지 않았다(통과로 집계하지 않음)"
    return 0
  fi
  if ! contract_plan_prepare; then
    CONTRACT_GATE_DETAIL="PLAN_UNAVAILABLE: 계약 작성 계획을 만들 수 없어 명령을 실행하지 않았다 — $CHECK_PLAN_ERROR"
    return 3
  fi
  plan_fp="$(jq -r '.fingerprint' "$CONTRACT_PLAN_FILE")" && base="$(contract_operations_tree)" && root="$(pwd -P)" \
    && mkdir -p "$CONTRACT_PREFLIGHT_DIR" && dir="$root/$CONTRACT_PREFLIGHT_DIR" && sha="$(contract_file_sha "$candidate")" \
    && cp "$candidate" "$dir/candidate.json.tmp" && mv "$dir/candidate.json.tmp" "$dir/candidate.json" || return 2
  PC_NAME=contract-preflight; PC_VAR=CONTRACT_PREFLIGHT; PC_CMD="$CONTRACT_PREFLIGHT_CMD"; PC_TIMEOUT="${CONTRACT_PREFLIGHT_TIMEOUT_SEC:-120}"; PC_DIR="$CONTRACT_PREFLIGHT_DIR"
  PC_BASE=""; PC_SCOPE=""; PC_RESULT_ENV=1; PC_POST=_contract_preflight_post; PC_RESTORE_GUARD=all
  PC_ENV=("CONTRACT_PREFLIGHT_CONTRACT=$dir/candidate.json" "CONTRACT_PREFLIGHT_BASE_TREE=$base" "CONTRACT_PREFLIGHT_PLAN=$root/$CONTRACT_PLAN_FILE")
  PC_EXTRA="$(jq -nc --arg c "$sha" --arg b "$base" --arg p "$plan_fp" '{candidate_sha256:$c, base_tree:$b, plan_fingerprint:$p}')" || return 2
  _contract_preflight_reusable || rc=$?
  case "$rc" in
    0) echo "[$(date '+%F %T')] [contract-preflight] 재실행하지 않음 — 후보 계약·작업 트리·index·기준 tree·명령·제한 시간·계획이 모두 같은 직전 기록($(jq -r '.status' "$CONTRACT_PREFLIGHT_DIR/last.json"), #$(jq -r '.seq' "$CONTRACT_PREFLIGHT_DIR/last.json"))을 쓴다";;
    1) rc=0; project_check_run "contract-accept" || rc=$?;;
    *) return 2;;
  esac
  case "$rc" in
    0|50) jq -r '.items[] | select(.status == "UNKNOWN") | "  | UNKNOWN \(.code) [\([.record_id, .path, .check] | map(select(. != null)) | join(" · "))]: \(.message)"' "$CONTRACT_PREFLIGHT_DIR/last.json" || return 2;;
    20) jq -c '.items[] | select(.status == "FAIL")
          | {rule:"CONTRACT_PREFLIGHT_VIOLATION", pointer:""} + (if .record_id then {id:.record_id} else {} end) + {message:"\(.code): \(.message)"}
            + (if .path then {path:.path} else {} end) + (if .check then {check:.check} else {} end)' "$CHECK_RECORD" >> "$3" || return 2
        return 1;;
    30) CONTRACT_GATE_DETAIL="$CHECK_KIND: $CHECK_DETAIL (로그 $CHECK_LOG, 기록 $CHECK_RECORD)"; return 3;;
    *) return 2;;
  esac
}

# 직전 기록을 다시 쓸 수 있는가 — PASS·UNKNOWN 이고 이번 실행의 입력(PC_*)과 현재 tree·index 가 기록과 모두 같을 때만. 0 예 / 1 아니오 / 2 판정 실패
_contract_preflight_reusable() {
  local rec="$CONTRACT_PREFLIGHT_DIR/last.json" tree index
  [ -f "$rec" ] || return 1
  tree="$(snapshot_worktree_tree)" && index="$(compute_index_fingerprint)" || return 2
  jq -e --arg tree "$tree" --arg index "$index" --arg cmd "$PC_CMD" --arg to "$PC_TIMEOUT" --argjson in "$PC_EXTRA" '
    (.status == "PASS" or .status == "UNKNOWN") and .tree_after == $tree and .index_after == $index and .cmd == $cmd and (.timeout_sec | tostring) == $to
    and .candidate_sha256 == $in.candidate_sha256 and .base_tree == $in.base_tree and .plan_fingerprint == $in.plan_fingerprint' "$rec" >/dev/null 2>&1 || return 1
}

# 결과 봉투 해석(엔진의 기본 판정 뒤, 기록 전). 엔진이 실행 오류로 본 것(읽기 전용 위반·타임아웃·그 밖의 종료 코드)은 봉투가 무엇이라 하든 그대로다.
# 출력 없는 exit 1(NO_DIAGNOSTICS)만 예외다 — 이 검사의 진단은 출력이 아니라 봉투에 있다.
_contract_preflight_post() { # result-json-path
  local items=null fails=false unknowns=false
  if [ -s "$1" ]; then
    items="$(jq -sc '
      def text: type == "string" and test("\\S");
      if length == 1 and (.[0] | type == "object" and .version == 1 and (.items | type == "array")
          and all(.items[]; type == "object" and (.status | IN("PASS", "FAIL", "UNKNOWN")) and (.code | text) and (.message | text)
            and (. as $i | all("record_id", "path", "check"; . as $k | ($i | has($k) | not) or ($i[$k] | text)))
            and (.status == "PASS" or has("record_id") or has("path"))))
      then .[0].items else null end' "$1" 2>/dev/null)" || items=null
  fi
  PC_EXTRA="$(jq -c --argjson items "$items" --arg result "$1" '. + {result_valid:($items != null), items:($items // []), result:$result}' <<< "$PC_EXTRA")" || return 1
  case "$CHECK_STATUS:$CHECK_KIND" in PASS:|VIOLATION:|ERROR:NO_DIAGNOSTICS) ;; *) return 0;; esac
  if [ "$items" = null ]; then
    CHECK_STATUS=ERROR; CHECK_KIND=RESULT_INVALID
    CHECK_DETAIL="exit $CHECK_EXIT_CODE 인데 결과 JSON(CONTRACT_PREFLIGHT_RESULT=$1)이 없거나 계약({\"version\":1, \"items\":[{\"status\":\"PASS|FAIL|UNKNOWN\", \"code\":\"…\", \"message\":\"…\", \"record_id\":\"…\"?, \"path\":\"…\"?, \"check\":\"…\"?}]}, FAIL·UNKNOWN 은 record_id 나 path 필수)에 맞지 않는다"
    return 0
  fi
  fails="$(jq 'any(.[]; .status == "FAIL")' <<< "$items")" && unknowns="$(jq 'any(.[]; .status == "UNKNOWN")' <<< "$items")" || return 1
  CHECK_KIND=""; CHECK_DETAIL=""
  case "$CHECK_EXIT_CODE:$fails" in
    1:true) CHECK_STATUS=VIOLATION;;
    0:false)
      CHECK_STATUS=PASS
      if [ "$unknowns" = true ]; then
        CHECK_STATUS=UNKNOWN; CHECK_DETAIL="판정하지 못한 항목 $(jq '[.[] | select(.status == "UNKNOWN")] | length' <<< "$items")건 — 통과가 아니다"
      fi;;
    *) CHECK_STATUS=ERROR; CHECK_KIND=RESULT_INCONSISTENT
       CHECK_DETAIL="종료 코드와 결과 항목이 모순이다(exit $CHECK_EXIT_CODE, FAIL 항목 $(if [ "$fails" = true ]; then echo 있음; else echo 없음; fi)) — 계약 오류가 있으면 exit 1 과 FAIL 항목을, 없으면 exit 0 을 내야 한다";;
  esac
}
