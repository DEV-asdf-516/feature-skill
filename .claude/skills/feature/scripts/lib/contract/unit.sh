#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/lib/contract/unit.sh
# 구현 단위 manifest·unit 유효 계약 스냅샷·rolling implementation context.
# scripts/lib/bootstrap.sh 가 정해진 순서로 source 한다 — 직접 실행하지 않는다.
# (분리 전 config.sh 기준 1154–1570)
# =============================================================

# ---------- 구현 단위 manifest (implementation-units.json) ----------
# 계약 정본의 projection 이다 — 러너가 워커 진입 때 feature-contract project 로 만든다(작성·승인 대상이 아니다, design 4.9).
# 워커 단계는 이 파일을 units 배열 순서대로 **직렬** 실행한다 — unit 마다 워커 턴 → targeted test. unit 별 리뷰 없음, 병렬·DAG·우선순위 없음.
#   scope : feature-scope.json 과 같은 files/new_file_roots 의미. 전체 범위(lock)의 부분집합이어야 하며 위반 검사는 같은 feature_scope_violations 를 쓴다.
#   lock  : 워커 진입 시 implementation-units.lock.json 으로 확정(feature-scope.lock.json 과 같은 철학). 원본≠lock 이면 어느 쪽이 맞는지 정하지 않고 사람에게.
UNITS_MANIFEST_FILE="$WORK_DIR/implementation-units.json"
UNITS_MANIFEST_LOCK="$WORK_DIR/implementation-units.lock.json"
UNITS_MANIFEST_VERSION=2
units_manifest_present() { [ -f "$UNITS_MANIFEST_FILE" ]; }
units_manifest_file() { if [ -f "$UNITS_MANIFEST_LOCK" ]; then printf '%s' "$UNITS_MANIFEST_LOCK"; else printf '%s' "$UNITS_MANIFEST_FILE"; fi; }
# 스키마(schemas/implementation-units.schema.json, v2)를 jq 로 그대로 강제한다 — projection 이지만 lock 과 손편집을 같은 규칙으로 본다.
#   root/unit/scope additionalProperties false · version 2 · units ≥1 · id 순번 prefix + kebab · id 유일 · 순번이 배열 순서와 같이 증가 ·
#   implementation_refs/requirements ≥1 · targeted_test {argv ≥1, cwd, env_policy, timeout_sec?} · scope 는 feature-scope 와 같은 canonical 규칙(files/roots 중 하나 이상)
units_manifest_valid_file() { # manifest-path
  [ -f "$1" ] && jq -e --argjson v "$UNITS_MANIFEST_VERSION" "$JQ_PATH_DEFS"'
    def canonical: canonical_path;
    def nonempty_strings: type=="array" and length>0 and all(.[]; type=="string" and length>0);
    def strings: type=="array" and all(.[]; type=="string" and length>0);
    type=="object" and .version==$v and ((keys - ["version","units"])|length)==0
    and (.units|type=="array") and (.units|length)>=1
    and all(.units[]; type=="object"
      and ((keys - ["id","title","goal","implementation_refs","test_refs","dependency_refs","requirements","scope","targeted_test"])|length)==0
      and (.id|type=="string" and test("^[0-9]{2,}-[a-z0-9]+(-[a-z0-9]+)*$"))
      and (.title|type=="string" and length>0) and (.goal|type=="string" and length>0)
      and (.implementation_refs|nonempty_strings) and (.test_refs|strings) and ((.dependency_refs // [])|strings)
      and (.requirements|nonempty_strings)
      and (.targeted_test|type=="object" and ((keys - ["argv","cwd","env_policy","timeout_sec"])|length)==0
        and (.argv|nonempty_strings) and .cwd=="WORKTREE_ROOT" and .env_policy=="PROJECT_ISOLATED"
        and ((.timeout_sec // 1)|type=="number" and . >= 1 and . == floor))
      and (.scope|type=="object" and ((keys - ["files","new_file_roots"])|length)==0
        and (.files|type=="array") and ((.new_file_roots // [])|type=="array")
        and ((.files|length) + ((.new_file_roots // [])|length)) > 0
        and all(.files[]; canonical)
        and all((.new_file_roots // [])[]; type=="string" and (sub("/$"; "") | canonical))))
    and ([.units[].id] | length == (unique|length))
    and ([.units[].id | split("-")[0] | tonumber] as $n | all(range(1; $n|length); $n[.] > $n[.-1]))' \
    "$1" >/dev/null 2>&1
}
# unit scope 가 전체 범위(feature-scope lock) 밖으로 나가는 경로를 "<unit-id>:<path>" 로 출력 (빈 출력이면 부분집합).
#   files 는 전체 files 에 정확히 있거나 전체 roots 아래여야 하고, roots 는 전체 roots 와 같거나 그 아래여야 한다.
#   실행 시에는 전체 검사와 unit 검사를 둘 다 통과해야 하므로(둘 중 좁은 규칙이 이긴다) 여기서는 경로 포함 관계만 본다.
units_scope_outside_global() { # units-manifest global-scope-manifest
  jq -r --slurpfile g "$2" '
    ($g[0].files) as $gf | (($g[0].new_file_roots // []) | map(sub("/+$"; "") + "/")) as $gr
    | def covered_file: . as $p | (($gf | index($p)) != null) or any($gr[]; . as $r | $p | startswith($r));
      def covered_root: (sub("/+$"; "") + "/") as $p | any($gr[]; . as $r | $p == $r or ($p | startswith($r)));
      .units[] | .id as $id
      | ((.scope.files[] | select(covered_file | not) | "\($id):\(.)"),
         ((.scope.new_file_roots // [])[] | select(covered_root | not) | "\($id):\(.)"))' "$1"
}
units_manifest_hash() { # 원본 + lock 내용 해시 (없는 쪽은 MISSING). unit 워커 호출 전후로 비교한다.
  {
    for f in "$UNITS_MANIFEST_FILE" "$UNITS_MANIFEST_LOCK"; do
      printf '%s\0' "$f"; if [ -f "$f" ]; then cat "$f"; else printf 'MISSING'; fi; printf '\0'
    done
  } | sha256_stdin
}
# lock 확정: 없으면 원본을 복사. 있는데 원본과 다르면 2 (호출자가 중단 — 의도한 변경이면 impl 재합의 후 lock 을 지우고 재실행).
lock_units_manifest() {
  if [ ! -f "$UNITS_MANIFEST_LOCK" ]; then
    cp "$UNITS_MANIFEST_FILE" "$UNITS_MANIFEST_LOCK" || return 1
    return 0
  fi
  cmp -s "$UNITS_MANIFEST_FILE" "$UNITS_MANIFEST_LOCK" && return 0
  return 2
}
unit_ids() { jq -r '.units[].id' "$(units_manifest_file)"; }
units_progressed() {
  local id ud
  for id in $(unit_ids); do
    ud="$WORK_DIR/units/$id"
    [ -f "$ud/done.json" ] || [ -f "$ud/worker-before.tree" ] || [ -f "$ud/worker-result.json" ] && return 0
  done
  return 1
}
unit_json() { jq -c --arg id "$1" '.units[] | select(.id==$id)' "$(units_manifest_file)"; }
# unit spec 지문: lock 의 해당 unit 객체(정렬된 compact JSON)의 해시. done.json 의 spec_hash 와 대조해 spec 이 바뀐 unit 의 체크포인트를 무효화한다.
unit_spec_hash() { jq -Sc --arg id "$1" '.units[] | select(.id==$id)' "$(units_manifest_file)" | sha256_stdin; }
# ---------- unit 유효 계약(effective contract) 스냅샷 ----------
# unit JSON 해시(spec_hash)만으로는 "계약 레코드가 바뀌었는데 projection 은 그대로"인 경우를 못 잡는다. 그래서 unit 마다 그 unit 이 실제로 의존하는
# 계약 closure 를 스냅샷으로 남기고, 완료 판정·테스트-only 재개·DONE 확정·review 진입이 전부 같은 지문을 본다(design 4.10, feature-contract closure).
#   local  (그 unit 의 계약 — 바뀌면 그 unit 만 stale): unit 레코드 + closure 레코드(IMP·TST·DEC·DES·AC·REQ·SRC·AMD) + 결속된 사용자 결정
#   global (전역 입력 — 바뀌면 영향 unit 을 코드가 추정하지 않는다): conventions 계약 내용 · 어느 unit 에도 결속되지 않은 USER_DECISION · 계약 버전 묶음
# 비교는 canonical JSON 바이트 기반이다 — TOON 표현·key 순서 차이는 지문을 바꾸지 않는다.
# 파일:
#   units/<id>/contract/baseline/{local.json,global.json}    현재 세대의 기준 계약(최초 워커 호출 직전에 기록, unit 완료 시 완료 시점 계약으로 교체 — 옛 것은 history/NN)
#   units/<id>/contract/first/                               그 unit 의 최초 스냅샷(불변)
#   units/<id>/contract/contract.json                        {version, unit_id, local_fingerprint, global_fingerprint, fingerprint, baseline_source, source_tree, consensus_provenance, …}
#   units/<id>/worker-contract.json                          마지막 워커 턴(worker-unit.md)이 프롬프트로 받은 계약의 지문 — 테스트-only 재개·DONE 확정이 이것과 현재를 대조한다
#   units/<id>/changed-contract.diff                         재개 턴에 준 기준 계약 → 현재 계약의 closure diff(compact JSON {local:[{id,op,path}], global:[키]})
#   $WORK_DIR/.unit-contract/<id>/                           현재 계약 closure(파생물, 매번 덮어씀)
UNIT_CONTRACT_VERSION=2
UNIT_DONE_VERSION=2
UNIT_CONTRACT_IMPACT_FILE="$WORK_DIR/unit-contract-impact.json"   # 사용자의 명시적 영향 확정: {"version":2,"target_fingerprint":"<러너가 내준 값>","affected_units":[…],"unaffected_units":[…]}
UNIT_CONTRACT_DIFF_MAX_LINES="${UNIT_CONTRACT_DIFF_MAX_LINES:-400}" # 이보다 항목이 많은 변경 계약 diff 는 프롬프트에 싣지 않고(임의 절단 금지) 전체 파일을 읽게 한다
unit_contract_dir() { printf '%s/units/%s/contract' "$WORK_DIR" "$1"; }
unit_contract_fingerprint_of() { printf '%s:%s' "$1" "$2" | sha256_stdin; } # local global
# unit 의 현재 유효 계약을 out-dir/{local.json,global.json} 로 쓴다. 1 = 만들 수 없음(사유는 UC_WHY) — 호출자는 '영향 없음'으로 넘어가지 않는다.
UC_WHY=""; UC_LOCAL=""; UC_GLOBAL=""; UC_DIR=""
unit_contract_render() { # unit-id out-dir
  local out
  UC_WHY=""
  mkdir -p "$2" || { UC_WHY="렌더링 디렉터리 생성 실패: $2"; return 1; }
  out="$(contract_closure "$1" "$2" 2>&1)" || { UC_WHY="계약 closure 를 만들 수 없다(unit $1): $(printf '%s' "$out" | awk 'NR <= 5' | paste -sd' ' -)"; return 1; }
}
# 현재 계약 closure + 지문(UC_LOCAL/UC_GLOBAL/UC_DIR). 1 = 만들 수 없음(UC_WHY).
unit_contract_current() { # unit-id
  UC_DIR="${UNIT_CONTRACT_RENDER_ROOT:-$WORK_DIR/.unit-contract}/$1"; UC_LOCAL=""; UC_GLOBAL=""   # 미리 보기의 초안 기준 판정은 임시 루트에 렌더링한다
  unit_contract_render "$1" "$UC_DIR" || return 1
  UC_LOCAL="$(sha256_stdin < "$UC_DIR/local.json")"; UC_GLOBAL="$(sha256_stdin < "$UC_DIR/global.json")"
}
# 기준 계약 대비 현재 상태 한 단어:
#   CURRENT          local·global 모두 기준과 같다
#   STALE            이 unit 의 local 계약이 바뀌었다(또는 전역 변경에 대해 사용자가 '영향 있음'으로 확정했다)
#   IMPACT_REQUIRED  local 은 같고 전역 입력만 바뀌었다 — 영향 여부를 코드가 정하지 않는다
#   NO_BASELINE      기준 스냅샷이 없다(이 변경 이전의 산출물)
#   UNRESOLVED       계약 closure 를 만들 수 없다(unit 레코드 없음·정본 형식 오류)
unit_contract_status() { # unit-id
  local st meta; meta="$(unit_contract_dir "$1")/contract.json"
  unit_contract_current "$1" || { printf 'UNRESOLVED'; return 0; }
  # 판정 순서·결과는 version → local → global → impact 를 따로 읽던 것과 같다. JSON 값이 여럿인 파일은 CURRENT 가 될 수 없다
  st="$(jq -nj --argjson v "$UNIT_CONTRACT_VERSION" --arg l "$UC_LOCAL" --arg g "$UC_GLOBAL" "$JQ_SHELL_STR_DEF"'
    [inputs] as $all
    | if ($all | length) == 0 or any($all[]; type != "object" and type != "null") or ($all[-1].version == $v | not) then "NO_BASELINE"
      elif ($all | length) > 1 or ($all[0].local_fingerprint | shell_str) != $l then "STALE"
      elif ($all[0].global_fingerprint | shell_str) == $g then "CURRENT"
      elif ($all[0].impact_confirmed_global // "" | shell_str) == $g then "STALE"
      else "IMPACT_REQUIRED" end' "$meta" 2>/dev/null)" || st=NO_BASELINE
  printf '%s' "$st"
}
# 합의 입력의 유효 provenance(스냅샷 메타데이터 — 지문에는 넣지 않는다).
unit_contract_provenance() {
  local d=UNVERIFIED i=UNVERIFIED
  if consensus_pass_current design; then d=PASS; elif user_escalation_resolved_current design; then d=USER_RESOLVED; fi
  if consensus_pass_current impl; then i=PASS; elif user_escalation_resolved_current impl; then i=USER_RESOLVED; elif doc_gap_resolved_current; then i=DOC_GAP_RESOLVED; fi
  jq -nc --arg d "$d" --arg i "$i" '{design:$d, impl:$i}'
}
# 기준 계약 기록(교체): src-dir 의 local.json/global.json 을 baseline 으로. 기존 baseline·contract.json 은 history/NN 으로 옮겨 보존한다.
#   source: first-worker-call | unit-done | user-confirmed-unaffected | user-confirmed-affected(src-dir 빈 문자열 = 이전 계약을 알 수 없음, 지문 UNKNOWN)
unit_contract_write_baseline() { # unit-id source src-dir
  local id="$1" source="$2" src="$3" dir base n=1 l g tree
  dir="$(unit_contract_dir "$id")"; base="$dir/baseline"
  mkdir -p "$dir/history" || return 1
  if [ -d "$base" ]; then
    while [ -e "$dir/history/$(printf '%02d' "$n")" ]; do n=$((n + 1)); done
    mv "$base" "$dir/history/$(printf '%02d' "$n")" || return 1
    [ ! -f "$dir/contract.json" ] || cp "$dir/contract.json" "$dir/history/$(printf '%02d' "$n")/contract.json" || return 1
  fi
  mkdir -p "$base" || return 1
  if [ -n "$src" ]; then
    cp "$src/local.json" "$src/global.json" "$base/" || return 1
    l="$(sha256_stdin < "$base/local.json")"; g="$(sha256_stdin < "$base/global.json")"
  else
    : > "$base/local.json"; : > "$base/global.json"; l=UNKNOWN; g=UNKNOWN
  fi
  [ -d "$dir/first" ] || cp -R "$base" "$dir/first" || return 1
  tree="$(snapshot_worktree_tree)" || return 1
  jq -n --argjson v "$UNIT_CONTRACT_VERSION" --arg id "$id" --arg l "$l" --arg g "$g" --arg fp "$(unit_contract_fingerprint_of "$l" "$g")" \
    --arg source "$source" --arg tree "$tree" --argjson prov "$(unit_contract_provenance)" --arg now "$(date '+%FT%T%z')" \
    '{version:$v, unit_id:$id, local_fingerprint:$l, global_fingerprint:$g, fingerprint:$fp, baseline_source:$source,
      source_tree:$tree, consensus_provenance:$prov, recorded_at:$now}' > "$dir/contract.json.tmp" && mv "$dir/contract.json.tmp" "$dir/contract.json"
}
# 워커 턴(worker-unit.md) 직전: 기준 계약을 확정하고 [UNIT TURN]/[CHANGED CONTRACT] 블록과 worker-contract.json 을 만든다(모델 호출 없음).
#   kind 는 프롬프트 블록의 비어 있음이 아니라 러너 상태로 정한다 — 이 unit 의 워커 CLI 가 한 번이라도 시작됐으면(worker-before.tree) RESUME.
#   반환: 0 준비됨 / 1 계약 closure 를 만들 수 없음(UC_WHY) / 2 과거 진행 흔적은 있는데 기준 스냅샷이 없음(최초 실행으로 오판하지 않는다) / 3 기록 실패
UNIT_TURN_BLOCK=""; UNIT_CHANGED_CONTRACT_BLOCK=""
unit_contract_prepare_turn() { # unit-id unit-dir
  local id="$1" ud="$2" dir meta kind=FIRST prev cur diff_file items
  dir="$(unit_contract_dir "$id")"; meta="$dir/contract.json"
  unit_contract_current "$id" || return 1
  [ ! -f "$ud/worker-before.tree" ] || kind=RESUME
  # Retiring a worker attempt for recovery preserves its accepted contract
  # baseline; the next worker still needs the real contract delta.
  if [ -n "${CHAIN_RECOVERY_ID:-}" ] &&
      chain_recovery_attempt_phase "$id" attempt.ready &&
      [ -f "$(chain_recovery_result_dir)/results/$id/retired/worker-before.tree" ]; then
    kind=RESUME
  fi
  cur="$(unit_contract_fingerprint_of "$UC_LOCAL" "$UC_GLOBAL")"
  if ! jq -e --argjson v "$UNIT_CONTRACT_VERSION" '.version==$v' "$meta" >/dev/null 2>&1; then
    if [ "$kind" = RESUME ] || [ -f "$ud/worker-result.json" ] || [ -f "$ud/done.json" ]; then return 2; fi
    unit_contract_write_baseline "$id" first-worker-call "$UC_DIR" || return 3
  elif [ "$kind" = FIRST ] && [ "$(jq -r '.fingerprint' "$meta")" != "$cur" ]; then
    # 스냅샷만 남기고 워커 CLI 는 시작되지 않았다(호출 직전 중단) — 워커가 본 적 없는 계약과의 diff 는 의미가 없으므로 최초 스냅샷을 현재로 다시 잡는다
    unit_contract_write_baseline "$id" first-worker-call "$UC_DIR" || return 3
  fi
  prev="$(jq -r '.fingerprint' "$meta")"
  diff_file="$ud/changed-contract.diff"
  if [ "$(jq -r '.local_fingerprint' "$meta")" = UNKNOWN ]; then
    printf '{"global":[],"local":[]}\n' > "$diff_file.tmp"
  else
    feature_contract diff --closure "$dir/baseline" "$UC_DIR" > "$diff_file.tmp"
  fi && mv "$diff_file.tmp" "$diff_file" || return 3
  items="$(jq '(.local | length) + (.global | length)' "$diff_file")" || return 3
  UNIT_TURN_BLOCK="kind=$kind
unit_id=$id
previous_contract_fingerprint=$prev
current_contract_fingerprint=$cur"
  if [ "$prev" = "$cur" ]; then
    UNIT_CHANGED_CONTRACT_BLOCK="none"
  elif [ "$(jq -r '.local_fingerprint' "$meta")" = UNKNOWN ]; then
    UNIT_CHANGED_CONTRACT_BLOCK="This unit has no previous contract snapshot (an artifact from before this feature, which the user confirmed as 'affected') — what changed cannot be given as a diff. Current full contract: $UC_DIR/local.json, $UC_DIR/global.json. Read both files in full and check the entire existing implementation against the current contract."
  elif [ "$items" -le "$UNIT_CONTRACT_DIFF_MAX_LINES" ]; then
    UNIT_CHANGED_CONTRACT_BLOCK="$(cat "$diff_file")
(The above is the whole diff — file: $diff_file. local = record IDs · fields changed in this unit's closure (op ADD|REMOVE|MODIFY), global = changed global input keys. Baseline: $dir/baseline/, current: $UC_DIR/)"
  else
    UNIT_CHANGED_CONTRACT_BLOCK="The changed contract diff has $items items, so it was not included in the prompt (it is never partially truncated). Full diff: $diff_file — read this **whole** file before implementing. Previous full contract: $dir/baseline/, current full contract: $UC_DIR/. If you cannot read the file to the end, do not implement; report undecided (kind=DOC_GAP, with decision_needed saying the changed contract diff could not be read) — a human checks it directly."
  fi
  jq -n --arg id "$id" --arg kind "$kind" --arg l "$UC_LOCAL" --arg g "$UC_GLOBAL" --arg fp "$cur" --arg prev "$prev" --arg now "$(date '+%FT%T%z')" \
    '{unit_id:$id, kind:$kind, local_fingerprint:$l, global_fingerprint:$g, fingerprint:$fp, previous_fingerprint:$prev, recorded_at:$now}' \
    > "$ud/worker-contract.json.tmp" && mv "$ud/worker-contract.json.tmp" "$ud/worker-contract.json" || return 3
}
# 마지막 워커 턴이 받은 계약 == 현재 계약인가. 과거 DONE 결과로 워커 없이 테스트부터 재개할 때와 done.json 확정 직전에 본다.
unit_worker_contract_current() { # unit-id unit-dir
  [ -f "$2/worker-contract.json" ] || return 1
  unit_contract_current "$1" || return 1
  [ "$(jq -r '.fingerprint // ""' "$2/worker-contract.json")" = "$(unit_contract_fingerprint_of "$UC_LOCAL" "$UC_GLOBAL")" ]
}
# 기준 계약 대비 이 unit closure 의 차이가 문구 필드만인가(DEC-011): global 은 그대로, local 은 비어 있지 않고 모두 아래 필드의 MODIFY 다.
#   stdout: 바뀐 [{id, path, op}](diff 를 계산했을 때). 0 = 문구만 / 1 = 아니거나 판정 불가(기준 스냅샷 없음·closure 불가)
#   문구만이어도 혼자서는 아무것도 유지하지 않는다 — 사용자의 '영향 없음' 확정과 워커 없는 재검증 통과가 함께 있어야 완료를 유지한다(unit-run.sh)
UNIT_TEXT_ONLY_PATHS='["/statement","/contract","/reason","/responsibility","/behavior","/scenario","/observable","/title","/goal"]'
unit_contract_text_only() { # unit-id
  local dir diff; dir="$(unit_contract_dir "$1")"
  [ -f "$dir/baseline/local.json" ] && [ -f "$dir/contract.json" ] || return 1
  [ "$(jq -r '.local_fingerprint' "$dir/contract.json" 2>/dev/null)" != UNKNOWN ] || return 1
  unit_contract_current "$1" || return 1
  diff="$(feature_contract diff --closure "$dir/baseline" "$UC_DIR")" || return 1
  jq -c '[.local[] | {id, path, op}]' <<< "$diff" || return 1
  jq -e --argjson ok "$UNIT_TEXT_ONLY_PATHS" '(.global | length) == 0 and (.local | length) > 0
    and all(.local[]; .op == "MODIFY" and (.path as $p | any($ok[]; . == $p)))' <<< "$diff" >/dev/null
}
# 기준 계약과 달라진 **이 unit 의** 차이가 '구현 후 gap 의 사용자 해결'로 설명되는가(design 4.11 unit 계약 drift 덮음 조건). 모두 만족할 때만 true:
#   ① 해결 provenance 가 현재 입력에 유효(doc_gap_resolved_current)하다
#   ② global 은 기준 그대로다
#   ③ closure 에서 바뀐 레코드가 모두, 이 unit 과 연결된 해결 gap 의 key 를 resolved_gap_refs 에 가진 DEC 다(그 gap 에 결속된 결정의 추가도 같은 key 로 덮인다)
# gap 과 unit 의 연결은 gap 의 구조화된 경로(doc_gap_links 가 해석한 paths) 중 하나 이상이 이 unit 의 scope(files / new_file_roots) 안인 것이다.
# 해결된 gap key 목록은 doc-gap-resume.json(doc_gap_links)에서 얻는다. gap 과 무관한 레코드까지 같이 바뀌었으면 그 unit 은 정상 stale 이다.
_unit_links_tags() { # unit-json links-json(doc_gap_links) → 그 unit scope 와 연결된 gap 의 key 배열
  jq -c --argjson u "$1" '
    ($u.scope.files // []) as $f | [($u.scope.new_file_roots // [])[] | sub("/+$"; "")] as $r
    | [.[] | select(any(.paths[]; . as $p | any($f[]; . == $p) or any($r[]; . as $root | $p | startswith($root + "/")))) | .key]' <<< "$2"
}
# 기준 계약 대비 **이 unit 의** 차이를 진단 JSON 으로 낸다 — 판정은 하지 않는다(해결 provenance 를 보지 않는다). 1 = 진단 불가(기준 스냅샷 없음·closure 불가).
#   {unit, global_changed, linked_tags:[연결된 gap key], changed:[{block:"=== <id><path> ===", approach:bool, tagged:bool, mentions:[적힌 후보 gap key]}]}
#   approach = 바뀐 레코드가 DEC(또는 gap 에 결속된 결정)다 · tagged = 그 레코드가 이 unit 과 연결된 gap key 를 가진다 · mentions = 연결 여부와 무관하게 가진 gap key
unit_contract_drift_json() { # unit-id
  local id="$1" dir uj links tags diff
  dir="$(unit_contract_dir "$id")"
  [ -f "$dir/baseline/local.json" ] && [ -f "$dir/contract.json" ] || return 1
  [ "$(jq -r '.local_fingerprint' "$dir/contract.json")" != UNKNOWN ] || return 1
  unit_contract_current "$id" || return 1
  diff="$(feature_contract diff --closure "$dir/baseline" "$UC_DIR")" || return 1
  uj="$(unit_json "$id")"; [ -n "$uj" ] || return 1
  links="$(doc_gap_links)" || return 1
  tags="$(_unit_links_tags "$uj" "$links")" || return 1
  jq -nc --arg id "$id" --argjson d "$diff" --slurpfile cur "$UC_DIR/local.json" --argjson tags "$tags" --argjson links "$links" '
    ($cur[0].records + $cur[0].decisions) as $recs
    | def keys_of($i): [$recs[] | select(.id == $i) | ((.resolved_gap_refs // []) + (if .link then [.link.key] else [] end))[]];
    {unit:$id, global_changed:(($d.global | length) > 0), linked_tags:$tags,
     changed:[$d.local[] | keys_of(.id) as $k
       | {block:("=== " + .id + .path + " ==="), approach:(((.id | startswith("DEC-")) or (.id | startswith("UD-"))) and .op != "REMOVE"),
          tagged:any($k[]; . as $x | $tags | index($x) != null),
          mentions:[$links[].key | select(. as $x | $k | index($x) != null)]}]}'
}
unit_contract_drift_covered() { # unit-id
  local d
  doc_gap_resolved_current || return 1
  d="$(unit_contract_drift_json "$1")" || return 1
  jq -e '(.global_changed|not) and (.linked_tags|length) > 0 and (.changed|length) > 0 and all(.changed[]; .approach and .tagged)' <<< "$d" >/dev/null 2>&1
}
# 완료 체크포인트가 유효한가: run-state 는 힌트일 뿐이고 실제 판정은 units/<id>/done.json 의 내용 + 현재 spec 지문 + **현재 유효 계약 지문** 교차 확인이다.
# 문서가 달라졌는데 unit JSON 이 같다는 이유로 DONE 을 재사용하지 않는다. done.json 포맷(version 2)만 맞춘다고 유효해지지 않는다 — 기준 스냅샷과 현재 계약이 같아야 한다.
unit_worker_rerun_owe() { # unit-dir reason unit-contract-fingerprint
  local dest="$1/worker-rerun-owed.json"
  # Do not discard a more specific failure if an obligation is already recorded.
  [ ! -f "$dest" ] || return 0
  jq -n --arg why "$2" --arg fp "$3" --arg now "$(date '+%FT%T%z')" '{version:1, reason:$why, unit_contract_fingerprint:$fp, recorded_at:$now}' \
    > "$dest.tmp" && mv "$dest.tmp" "$dest"
}
# Either side of a released recovery may survive a partial metadata loss.
# Dangling links also count as records; the existing reader decides validity.
unit_recovery_records_present() {
  [ -e "$WORK_DIR/recovery/approved" ] || [ -L "$WORK_DIR/recovery/approved" ] ||
    [ -e "$WORK_DIR/recovery/obligations" ] || [ -L "$WORK_DIR/recovery/obligations" ]
}
unit_done_contract_valid() { # unit-id [record] — record: 복구 코드가 완료 기록 자체의 유효성만 물을 때(해제된 세대의 재검증 의무는 보지 않는다)
  local done="$WORK_DIR/units/$1/done.json" st
  if [ -n "${CHAIN_RECOVERY_PLAN:-}" ]; then
    chain_recovery_unit_admissible "$1" || return 1
  elif [ "${2:-}" != record ] && unit_recovery_records_present; then
    declare -F chain_recovery_unit_admissible >/dev/null || source "$(dirname "${BASH_SOURCE[0]}")/chain-recovery.sh"
    chain_recovery_unit_admissible "$1" || return 1
  fi
  [ -f "$done" ] && [ ! -f "${done%/*}/worker-rerun-owed.json" ] || return 1
  jq -e --arg id "$1" --arg h "$(unit_spec_hash "$1")" --argjson v "$UNIT_DONE_VERSION" \
    '.version==$v and .unit_id==$id and .spec_hash==$h and .worker_status=="DONE" and .targeted_test_status=="PASS"
     and (.unit_contract_fingerprint|type=="string" and length>0)' "$done" >/dev/null 2>&1 || return 1
  [ "$(jq -r '.unit_contract_fingerprint' "$done")" = "$(jq -r '.fingerprint // ""' "$(unit_contract_dir "$1")/contract.json" 2>/dev/null)" ] || return 1
  st="$(unit_contract_status "$1")"
  case "$st" in
    CURRENT) return 0;;
    STALE|IMPACT_REQUIRED) unit_contract_drift_covered "$1";;
    *) return 1;;
  esac
}
# Incoming obligations are part of reuse, while recovery can still inspect the
# intrinsic old completion to decide whether targeted revalidation is possible.
unit_done_valid() {
  unit_done_contract_valid "$@" || return 1
  [ "${2:-}" = record ] || unit_handoff_checkpoint_valid "$1"
}
# 한 번의 읽기 전용 검사 안에서만 사용한다. 모델·검사·상태 쓰기를 넘어서 캐시하지 않는다.
# 모든 대상이 CURRENT인 경우만 성공하며, 이전 런타임·손상·drift·복구는 원래 판정으로 돌린다.
unit_checkpoint_batch() ( # preflight | all | prefix [stop-before-id] → 검증한 unit id 한 줄씩
  set -o pipefail
  local mode="$1" stop="${2:-}" order id dir manifest specs hashes handoff_rc=0
  local files=() ids=() opts=()
  [ -z "${CHAIN_RECOVERY_PLAN:-}" ] && ! unit_recovery_records_present || return 1
  [ -f "$UNITS_MANIFEST_LOCK" ] && [ -f "$CONTRACT_FILE" ] || return 1
  manifest="$(units_manifest_file)" || return 1
  order="$(unit_ids)" || return 1
  while IFS= read -r id; do
    [[ "$id" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
    [ "$id" != "$stop" ] || break
    dir="$WORK_DIR/units/$id"
    if [ "$mode" = preflight ]; then
      [ -f "$dir/done.json" ] || [ -f "$dir/worker-before.tree" ] || [ -f "$dir/worker-result.json" ] || continue
    else
      if [ ! -f "$dir/done.json" ] && [ "$mode" = prefix ]; then break; fi
      [ -f "$dir/done.json" ] && [ ! -e "$dir/worker-rerun-owed.json" ] && [ ! -L "$dir/worker-rerun-owed.json" ] || return 1
      files+=("$dir/done.json")
    fi
    [ -f "$dir/contract/contract.json" ] || return 1
    files+=("$dir/contract/contract.json")
    ids+=("$id")
  done <<< "$order"
  [ "${#ids[@]}" -ge 2 ] || return 1
  # unit_spec_hash와 같은 정렬·줄 끝 LF를 쓴다. 명령 치환이 제거한 마지막 LF는 <<<가 복원한다.
  specs="$(jq -Sc '.units[]' "$manifest")" || return 1
  [ ! -f "$DECISIONS_JOURNAL" ] || opts+=(--journal "$DECISIONS_JOURNAL")
  hashes="$({ conventions_contract_content || printf '(absent)'; } |
    feature_contract closure --checkpoint-specs /dev/fd/9 --conventions - ${opts[@]+"${opts[@]}"} "$CONTRACT_FILE" 9<<< "$specs")" || return 1
  jq -ne --arg wd "$WORK_DIR" --arg mode "$mode" --arg order "$order" --argjson hashes "$hashes" \
    --argjson cv "$UNIT_CONTRACT_VERSION" --argjson dv "$UNIT_DONE_VERSION" --argjson n "${#ids[@]}" '
    ($hashes.units | INDEX(.id)) as $h
    | ($hashes.units | map(.id)) as $ids
    | if (($ids | join("\n")) != $order or ($h|length) != ($ids|length)) then false
      else
        (reduce inputs as $row ({}; .[input_filename] += [$row])) as $records
        | [$ids[] as $id | ($wd + "/units/" + $id) as $dir
           | $records[$dir + "/contract/contract.json"] as $meta
           | select($meta != null)
           | $records[$dir + "/done.json"] as $done
           | (($meta|length)==1 and $meta[0].version==$cv and
              $meta[0].local_fingerprint==$h[$id].local and
              $meta[0].global_fingerprint==$hashes.global and
              ($mode=="preflight" or (
                ($done|length)==1 and $done[0].version==$dv and $done[0].unit_id==$id and
                $done[0].spec_hash==$h[$id].spec and $done[0].worker_status=="DONE" and
                $done[0].targeted_test_status=="PASS" and
                ($done[0].unit_contract_fingerprint | type=="string" and length>0) and
                $done[0].unit_contract_fingerprint==$meta[0].fingerprint)))]
        | length==$n and all
      end' "${files[@]}" >/dev/null || return 1
  if [ "$mode" != preflight ]; then
    # Keep the no-handoff batched path batched. Re-read on each call, never
    # cache graph absence across a worker/check boundary.
    jq -es 'any(.[]; has("handoffs") or has("completed_handoffs") or has("incoming_handoffs"))' "${files[@]}" >/dev/null || handoff_rc=$?
    case "$handoff_rc" in
      0) for id in "${ids[@]}"; do unit_handoff_checkpoint_valid "$id" || return 1; done;;
      1) ;;
      *) return 1;;
    esac
  fi
  printf '%s\n' "${ids[@]}"
)

all_units_done() {
  if ! unit_checkpoint_batch all >/dev/null 2>&1; then
    local id; for id in $(unit_ids); do unit_done_valid "$id" || return 1; done
  fi
  unit_handoffs_settled
}

# ---------- unit 간 rolling implementation context ----------
# 파일: $WORK_DIR/implementation-context.json = {version, completed_units[], facts[{kind,subject,note,source_unit}]}.
# source of truth 가 아니다(실제 코드 → 합의 문서 → 이 파일). 각 완료 unit 의 units/<id>/context-updates.json(워커 → test-fix 순서의
# context_updates 원본)이 원천이고 이 파일은 그로부터 **재구성되는 파생 상태**다 — 러너는 의미를 해석하지 않고 upsert/remove 만 적용한다.
#   identity  : (kind, subject). 같은 키의 upsert 는 제자리 교체(append 아님), remove 는 삭제. 한 update 안에서는 remove → upsert 순.
#   확정 시점 : unit 워커 DONE → targeted test PASS → context-updates.json → done.json. 실패한 unit 의 update 는 확정되지 않는다.
#   resume    : lock 순서대로 done 체크포인트가 유효한(내용 + spec_hash) 연속 prefix 만 fold 한다 — 무효화된 체크포인트의 update 는 재사용하지 않는다.
IMPL_CONTEXT_FILE="$WORK_DIR/implementation-context.json"
IMPL_CONTEXT_VERSION=1
impl_context_empty() { jq -nc --argjson v "$IMPL_CONTEXT_VERSION" '{version:$v, completed_units:[], facts:[]}'; }
# 결과 JSON(워커/test-fix) 의 context_updates 를 정규화해 한 줄로 낸다(없으면 빈 update). source 는 산출물 접두(worker, test-fix-01 …).
context_update_of() { # result-json source-label
  jq -c --arg src "$2" '{source:$src, upsert:((.context_updates.upsert // []) | map({kind,subject,note})), remove:((.context_updates.remove // []) | map({kind,subject}))}' "$1"
}
# fold: base facts 배열(JSON 문자열) 에 updates 배열(파일)을 순서대로 적용한 facts 배열을 낸다. 결정론적 — 병합·요약 판단 없음.
fold_context_updates() { # base-facts-json updates-file source-unit
  jq -c --argjson base "$1" --arg unit "$3" '
    reduce .[] as $u ($base;
      reduce ($u.remove // [])[] as $r (.; map(select((.kind==$r.kind and .subject==$r.subject) | not)))
      | reduce ($u.upsert // [])[] as $f (.;
          ({kind:$f.kind, subject:$f.subject, note:$f.note, source_unit:$unit}) as $new
          | if any(.[]; .kind==$f.kind and .subject==$f.subject)
            then map(if .kind==$f.kind and .subject==$f.subject then $new else . end)
            else . + [$new] end))' "$2"
}
# implementation-context.json 재구성: lock 순서대로 완료 체크포인트가 유효한 unit 의 context-updates.json 을 fold 한다.
#   stop-id 가 있으면 그 unit 직전까지(현재 unit 워커 호출 전) — 그 앞의 unit 이 하나라도 무효면 실패(조용히 건너뛰지 않는다).
#   stop-id 가 없으면 첫 무효 unit 에서 멈춘다(그 뒤 unit 의 update 는 무효 unit 재실행 뒤 다시 포함된다).
impl_context_write() { # [stop-id]
  local stop="${1:-}" id facts='[]' done_ids='[]' upd prefix=""
  prefix="$(unit_checkpoint_batch prefix "$stop" 2>/dev/null)" || prefix=""
  for id in $(unit_ids); do
    [ "$id" != "$stop" ] || { stop=""; break; }
    if [[ $'\n'"$prefix"$'\n' != *$'\n'"$id"$'\n'* ]] && ! unit_done_valid "$id"; then
      [ -z "$stop" ] || return 1
      break
    fi
    upd="$WORK_DIR/units/$id/context-updates.json"
    if [ -f "$upd" ]; then
      facts="$(jq -c '.updates' "$upd" | fold_context_updates "$facts" /dev/stdin "$id")" || return 1
    else
      echo "[WARN] unit $id: context-updates.json 없음(이 변경 이전의 체크포인트) — 해당 unit 의 문맥 없이 진행" >&2
    fi
    done_ids="$(jq -c --arg id "$id" '. + [$id]' <<<"$done_ids")"
  done
  [ -z "$stop" ] || return 1   # stop-id 가 unit 목록에 없음
  jq -n --argjson v "$IMPL_CONTEXT_VERSION" --argjson u "$done_ids" --argjson f "$facts" '{version:$v, completed_units:$u, facts:$f}' \
    > "$IMPL_CONTEXT_FILE.tmp" && mv "$IMPL_CONTEXT_FILE.tmp" "$IMPL_CONTEXT_FILE"
}
# 문맥 변화분(delta): base(워커 세션이 이미 받은 문맥 텍스트)에서 현재 $IMPL_CONTEXT_FILE(target)로 가는 새 완료 unit 들의 context-updates 를,
# 같은 fold 로 base 에 다시 적용해 target 의 facts 와 완전히 같을 때만 낸다 → {base_sha, target_sha, added_units, updates:[{unit_id, updates}]} 한 줄.
# 실패하면 사유 한 줄을 stderr 에 쓰고 1 — 호출자는 전문(full)을 싣는다. sha 는 양쪽 모두 명령 치환으로 읽은 텍스트(끝 줄바꿈 제거)에 대해 잰다.
impl_context_delta() { # base-context-json-text
  local base target added id upd facts updates='[]'
  base="$(printf '%s' "$1" | jq -c '.' 2>/dev/null)" && target="$(jq -c '.' "$IMPL_CONTEXT_FILE" 2>/dev/null)" && [ -n "$base" ] && [ -n "$target" ] \
    || { echo "문맥 JSON 을 읽을 수 없다" >&2; return 1; }
  jq -en --argjson b "$base" --argjson t "$target" '$b.version == $t.version' >/dev/null \
    || { echo "base·target 의 version 이 다르다" >&2; return 1; }
  added="$(jq -nc --argjson b "$base" --argjson t "$target" '($b.completed_units | length) as $n
    | if ($t.completed_units[0:$n]) == $b.completed_units then $t.completed_units[$n:] else null end' 2>/dev/null)"
  [ -n "$added" ] && [ "$added" != null ] || { echo "base 의 completed_units 가 target 의 앞부분이 아니다" >&2; return 1; }
  [ "$(jq 'length' <<<"$added")" -gt 0 ] || { echo "새로 완료된 unit 이 없다" >&2; return 1; }
  facts="$(jq -c '.facts' <<<"$base")"
  for id in $(jq -r '.[]' <<<"$added"); do
    upd="$WORK_DIR/units/$id/context-updates.json"
    if [ -f "$upd" ]; then
      facts="$(jq -c '.updates' "$upd" | fold_context_updates "$facts" /dev/stdin "$id" 2>/dev/null)" && [ -n "$facts" ] \
        || { echo "unit $id: context-updates.json 을 base 에 적용하지 못했다" >&2; return 1; }
      updates="$(jq -c --arg id "$id" --slurpfile u "$upd" '. + [{unit_id:$id, updates:$u[0].updates}]' <<<"$updates")" || return 1
    else
      updates="$(jq -c --arg id "$id" '. + [{unit_id:$id, updates:[]}]' <<<"$updates")" || return 1
    fi
  done
  [ "$(jq -Sc '.' <<<"$facts")" = "$(jq -Sc '.facts' <<<"$target")" ] \
    || { echo "base 에 새 완료 unit($(jq -r 'join(",")' <<<"$added"))의 updates 를 적용한 facts 가 target 의 facts 와 다르다" >&2; return 1; }
  jq -nc --arg bs "$(printf '%s' "$1" | sha256_stdin)" --arg ts "$(printf '%s' "$(cat "$IMPL_CONTEXT_FILE")" | sha256_stdin)" --argjson a "$added" --argjson u "$updates" \
    '{base_sha:$bs, target_sha:$ts, added_units:$a, updates:$u}'
}

# Structured cross-unit obligations share the unit checkpoint lifecycle.
source "$(dirname "${BASH_SOURCE[0]}")/handoff.sh"
