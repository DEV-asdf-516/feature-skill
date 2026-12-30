#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/contract-impact.sh
# unit 계약 영향 확정 요구·적용, 완료 체크포인트의 현재 계약 게이트, --contract-impact 미리 보기
# feature-run.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
# =============================================================

apply_unit_contract_impact() { # unit-id affected|unaffected|unaffected_text_only [target-fingerprint]
  local id="$1" dec="$2" ud="$WORK_DIR/units/$1" dir meta compose
  dir="$(unit_contract_dir "$id")"; meta="$dir/contract.json"
  unit_contract_current "$id" || env_error "unit $id: 계약 렌더링 실패 — $UC_WHY"
  if [ "$dec" = unaffected_text_only ]; then
    # 문구만 바뀐 완료 unit(DEC-011): 재검증 표식만 남긴다. 기준 계약·worker-contract.json·done.json 은 그대로라 재검증이 통과하기 전까지는 답이 없던 것과 같은 STALE unit 이다
    jq -n --arg fp "$(unit_contract_fingerprint_of "$UC_LOCAL" "$UC_GLOBAL")" --arg tfp "$3" --arg now "$(date '+%FT%T%z')" \
      '{version:1, unit_contract_fingerprint:$fp, target_fingerprint:$tfp, confirmed_at:$now}' > "$ud/reverify.json.tmp" \
      && mv "$ud/reverify.json.tmp" "$ud/reverify.json" || env_error "unit $id: 재검증 표식(reverify.json) 기록 실패"
    return 0
  fi
  if [ "$dec" = affected ] || [ "$dec" = affected_text_only ]; then
    # A new affected decision supersedes an earlier no-impact approval, including after a timeout.
    if [ "$dec" = affected_text_only ] || [ -f "$ud/reverify.json" ]; then
      unit_worker_rerun_owe "$ud" "사용자가 영향 있음을 확정" "$(unit_contract_fingerprint_of "$UC_LOCAL" "$UC_GLOBAL")" \
        || env_error "unit $id: 영향 있음에 따른 워커 재실행 의무 기록 실패"
      [ ! -f "$ud/reverify.json" ] || mv "$ud/reverify.json" "$ud/reverify.superseded.$(date '+%Y%m%d-%H%M%S').json" \
        || env_error "unit $id: 이전 영향 없음 표식 보관 실패"
    fi
    [ "$dec" != affected_text_only ] || return 0
  fi
  if [ "$dec" = unaffected ]; then
    if [ -f "$meta" ]; then
      compose="$WORK_DIR/.unit-contract/$id.rebase"
      mkdir -p "$compose" && cp "$dir/baseline/local.json" "$compose/local.json" && cp "$UC_DIR/global.json" "$compose/global.json" || env_error "unit $id: 기준 계약 전역 부분 갱신 준비 실패"
      unit_contract_write_baseline "$id" user-confirmed-unaffected "$compose" || env_error "unit $id: 기준 계약 기록 실패"
    else
      unit_contract_write_baseline "$id" user-confirmed-unaffected "$UC_DIR" || env_error "unit $id: 기준 계약 기록 실패"
      # 사용자가 '현재 문서 == 첫 시도 당시 문서'로 확정했다 — 이미 있는 워커 결과가 받은 계약도 현재 계약으로 본다(테스트-only 재개 판정용)
      if [ -f "$ud/worker-result.json" ] && [ ! -f "$ud/worker-contract.json" ]; then
        jq -n --arg id "$id" --arg l "$UC_LOCAL" --arg g "$UC_GLOBAL" --arg fp "$(unit_contract_fingerprint_of "$UC_LOCAL" "$UC_GLOBAL")" --arg now "$(date '+%FT%T%z')" \
          '{unit_id:$id, kind:"USER_CONFIRMED_BASELINE", local_fingerprint:$l, global_fingerprint:$g, fingerprint:$fp, previous_fingerprint:$fp, recorded_at:$now}' \
          > "$ud/worker-contract.json.tmp" && mv "$ud/worker-contract.json.tmp" "$ud/worker-contract.json" || env_error "unit $id: worker-contract.json 기록 실패"
      fi
    fi
    if [ -f "$ud/done.json" ]; then
      jq --argjson v "$UNIT_DONE_VERSION" --arg fp "$(jq -r '.fingerprint' "$meta")" --arg tfp "$(jq -r '.target_fingerprint' "$UNIT_CONTRACT_IMPACT_FILE")" --arg now "$(date '+%FT%T%z')" \
        '.contract_determinations=((.contract_determinations // []) + [{decision:"unaffected", by:"unit-contract-impact.json", target_fingerprint:$tfp, from_version:.version, at:$now}])
         | .version=$v | .unit_contract_fingerprint=$fp' "$ud/done.json" > "$ud/done.json.tmp" && mv "$ud/done.json.tmp" "$ud/done.json" || env_error "unit $id: done.json 갱신 실패"
    fi
  elif [ -f "$meta" ]; then
    jq --arg g "$UC_GLOBAL" --arg now "$(date '+%FT%T%z')" '.impact_confirmed_global=$g | .impact_confirmed_at=$now' "$meta" > "$meta.tmp" && mv "$meta.tmp" "$meta" || env_error "unit $id: contract.json 갱신 실패"
  else
    unit_contract_write_baseline "$id" user-confirmed-affected "" || env_error "unit $id: 기준 계약 기록 실패"
  fi
}
units_contract_preflight() { # check | apply | preview(읽기 전용 — 답 템플릿 JSON 을 stdout 에, 아무것도 쓰지 않고 멈추지 않는다)
  local mode="$1" id ud st need="" why="" unresolved="" dir bad ts targets="" target_fp optional="" optional_json='[]' changes
  [ -f "$UNITS_MANIFEST_LOCK" ] || { [ "$mode" = preview ] && units_manifest_present; } || return 0
  unit_checkpoint_batch preflight >/dev/null 2>&1 && return 0
  for id in $(unit_ids); do
    ud="$WORK_DIR/units/$id"
    { [ -f "$ud/done.json" ] || [ -f "$ud/worker-before.tree" ] || [ -f "$ud/worker-result.json" ]; } || continue
    st="$(unit_contract_status "$id")"
    case "$st" in
      UNRESOLVED) unit_contract_current "$id" || true; unresolved="$unresolved[$id] $UC_WHY ; ";;
      NO_BASELINE)
        unit_contract_current "$id" || env_error "unit $id: 계약 렌더링 실패 — $UC_WHY"
        targets="$targets$id"$'\t'"$st"$'\t'"$UC_LOCAL"$'\t'"$UC_GLOBAL"$'\n'
        need="$need$id "; why="$why[$id] 계약 스냅샷 없음(이 기능 이전의 산출물 — 현재 문서가 첫 시도 당시와 같은지 증명할 수 없다) ; ";;
      IMPACT_REQUIRED)
        # 전역 입력만 바뀐 완료 unit. 구현 후 gap 의 사용자 해결은 전역 계약을 바꾸지 않으므로(unit_contract_drift_covered ②) 그 예외는 여기 해당하지 않는다.
        if [ -f "$ud/done.json" ]; then
          dir="$(unit_contract_dir "$id")"
          unit_contract_current "$id" || env_error "unit $id: 계약 렌더링 실패 — $UC_WHY"
          [ "$mode" = preview ] || feature_contract diff --closure "$dir/baseline" "$UC_DIR" > "$ud/global-impact.diff" || env_error "unit $id: 전역 입력 diff 계산 실패"
          targets="$targets$id"$'\t'"$st"$'\t'"$UC_LOCAL"$'\t'"$UC_GLOBAL"$'\n'
          need="$need$id "; why="$why[$id] 완료된 unit 인데 전역 입력이 바뀜(diff: $ud/global-impact.diff) ; "
        fi;;
      STALE)
        # 문구 필드만 바뀐 완료 unit(DEC-011) — 선택 대상이다: 답이 없거나 affected 면 종전대로 워커 재실행, unaffected 면 워커 없는 재검증 표식만 남긴다
        if [ -f "$ud/done.json" ] && ! unit_done_valid "$id" && changes="$(unit_contract_text_only "$id")"; then
          unit_contract_current "$id" || env_error "unit $id: 계약 렌더링 실패 — $UC_WHY"
          targets="$targets$id"$'\t'TEXT_ONLY$'\t'"$UC_LOCAL"$'\t'"$UC_GLOBAL"$'\n'
          optional="$optional$id "
          optional_json="$(jq -c --arg id "$id" --arg l "$UC_LOCAL" --arg g "$UC_GLOBAL" --argjson c "$changes" \
            '. + [{id:$id, local_fingerprint:$l, global_fingerprint:$g, changes:[$c[] | {id, path}]}]' <<< "$optional_json")" || env_error "unit $id: 문구만 바뀐 unit 목록 기록 실패"
        fi;;
    esac
  done
  if [ -n "$unresolved" ] && [ "$mode" = apply ]; then
    stop_need_user UNIT_CONTRACT_IMPACT_REQUIRED "이미 진행된 unit 의 계약 closure 를 현재 정본에서 만들 수 없다 — '영향 없음'으로 넘어가지 않는다(모델 호출 0회). ${unresolved}unit 레코드가 정본에서 빠졌거나 정본 형식이 깨졌다. 정본을 초안 수용으로 고친 뒤 재실행(범위·분할이 바뀌면 impl 재합의)"
  fi
  [ -n "$need$optional" ] || return 0
  need="${need% }"; optional="${optional% }"
  # 확정 대상 지문: 필수·선택 대상 unit 의 (id, 상태, local 계약 지문, 전역 계약 지문). 사용자가 본 계약과 적용 시점의 계약이 같은지 이 값 하나로 대조한다.
  target_fp="$(printf '%s' "$targets" | sha256_stdin)"
  if [ "$mode" = preview ]; then
    jq -nc --arg fp "$target_fp" --arg need "$need" --argjson opt "$optional_json" \
      '{template:{version:2, target_fingerprint:$fp, affected_units:[], unaffected_units:[]}, required_units:($need | split(" ") | map(select(length > 0))), optional_units:$opt}'
    return 0
  fi
  printf '%s' "$targets" | jq -Rn --arg fp "$target_fp" --argjson opt "$optional_json" --arg now "$(date '+%FT%T%z')" \
    '{version:2, target_fingerprint:$fp, units:[inputs | select(length>0) | split("\t") | select(.[1] != "TEXT_ONLY") | {id:.[0], status:.[1], local_fingerprint:.[2], global_fingerprint:.[3]}],
      optional_units:$opt, generated_at:$now}' \
    > "$UNIT_CONTRACT_IMPACT_REQUEST.tmp" && mv "$UNIT_CONTRACT_IMPACT_REQUEST.tmp" "$UNIT_CONTRACT_IMPACT_REQUEST" || env_error "unit-contract-impact.request.json 기록 실패"
  if [ ! -f "$UNIT_CONTRACT_IMPACT_FILE" ]; then
    if [ -z "$need" ]; then
      # 선택 대상만 있으면 멈추지 않는다 — 답이 없으면 그 unit 은 종전대로 워커로 다시 돈다
      [ "$mode" != apply ] || log "문구 필드만 바뀐 완료 unit($optional) — 영향 확정 답이 없으므로 종전대로 워커로 다시 돈다. 워커 없이 재검증으로 유지하려면 다음 실행 전에 $UNIT_CONTRACT_IMPACT_FILE 에 {\"version\":2,\"target_fingerprint\":\"$target_fp\",\"affected_units\":[],\"unaffected_units\":[…]} 를 쓴다(내역: $UNIT_CONTRACT_IMPACT_REQUEST 의 optional_units)"
      return 0
    fi
    stop_need_user UNIT_CONTRACT_IMPACT_REQUIRED "unit 계약의 영향 여부를 코드가 정할 수 없다(모델 호출 0회, 자동 재실행·자동 원복 없음): ${why}영향 unit 을 명시적으로 확정하라 — $UNIT_CONTRACT_IMPACT_FILE 에 {\"version\":2,\"target_fingerprint\":\"$target_fp\",\"affected_units\":[…],\"unaffected_units\":[…]} 를 쓰고 재실행. target_fingerprint 는 지금 확정 대상인 계약의 지문이다(대상별 내역: $UNIT_CONTRACT_IMPACT_REQUEST) — 확정 뒤 계약 문서가 다시 바뀌면 이 값이 달라져 같은 확정이 적용되지 않는다. 대상 unit($need)을 빠짐없이 둘 중 한 목록에만 넣는다. unaffected = 이 변경이 그 unit 의 구현 계약에 영향이 없음(스냅샷 없던 unit 은 '현재 문서가 구현 당시와 같음')을 사용자가 확정 — 완료 체크포인트 유지. affected = 그 unit 을 변경 계약으로 다시 돌린다(뒤 unit 이 이미 완료돼 있으면 기존 UNIT_CHECKPOINT_CHAIN_STALE 정책대로 멈춘다). 다음부터 전역 변경에 덜 걸리려면 unit 에 의존하는 결정을 레코드의 user_decision_refs 로 결속한다${optional:+. 문구 필드만 바뀐 완료 unit($optional — 내역의 optional_units)은 넣지 않아도 된다: 넣지 않거나 affected 면 종전대로 워커로 다시 돌고, unaffected 면 워커 없이 unit 검사·targeted test 를 다시 돌려 통과할 때만 완료를 유지한다}"
  fi
  # 확정 파일의 형식·대상 일치는 check 단계에서도 본다 — 틀린 파일을 들고 합의 단계(유료 검증자)까지 갔다가 worker 진입에서 거부되지 않게 한다
  # 지문 대조는 check·apply 모두에서 한다 — apply 는 check 뒤에 합의 단계(디자이너의 문서 수정)를 지났을 수 있으므로 적용 직전의 현재 계약으로 다시 계산한 값이다.
  bad="$(jq -rs --arg need "$need" --arg opt "$optional" --arg fp "$target_fp" '
    ($need | split(" ") | map(select(length > 0))) as $n | ($opt | split(" ") | map(select(length > 0))) as $o
    | if length != 1 then "JSON 값이 정확히 하나가 아님(빈 파일이거나 값이 여럿)" else .[0]
    | (((.affected_units // []) + (.unaffected_units // [])) | if type == "array" then . else [] end) as $all
    | if type=="object" and .version==1 then "지문 없는 옛 형식(version 1) — 어떤 계약을 보고 확정했는지 증명할 수 없다. version 2 로 다시 확정하라(target_fingerprint 필수)"
      elif type!="object" or .version!=2 or (.target_fingerprint|type)!="string" or ((.affected_units // [])|type)!="array" or ((.unaffected_units // [])|type)!="array" then "형식이 {version:2, target_fingerprint:\"…\", affected_units:[], unaffected_units:[]} 가 아님"
      elif .target_fingerprint != $fp then "확정 당시의 계약 지문(\(.target_fingerprint))이 현재 확정 대상의 지문(\($fp))과 다름 — 확정한 뒤 계약 문서(절 본문·전역 입력·사용자 결정)나 대상 unit 이 다시 바뀌었다. 이전 판단을 그대로 적용하지 않는다: 현재 diff 를 다시 확인하고 target_fingerprint 를 현재 값으로 고쳐 다시 확정하라"
      elif ($all | length) != ($all | unique | length) or any($n[]; . as $x | $all | index($x) == null) or any($all[]; . as $x | ($n + $o) | index($x) == null)
        then "두 목록이 확정 대상 unit(\($n|join(", ")))을 빠짐없이 한 번씩 담고, 그 밖에는 문구만 바뀐 선택 대상(\(if ($o|length) == 0 then "없음" else ($o|join(", ")) end))만 담아야 한다(누락·중복·대상 아닌 unit)"
      else "" end end' "$UNIT_CONTRACT_IMPACT_FILE" 2>/dev/null)" || bad="JSON 파싱 실패"
  [ -z "$bad" ] || stop_need_user UNIT_CONTRACT_IMPACT_REQUIRED "$UNIT_CONTRACT_IMPACT_FILE 을 적용할 수 없다(모델 호출 0회) — $bad. 확정 대상: ${need:-없음}${optional:+ / 문구만 바뀐 선택 대상: $optional} (${why}), 현재 target_fingerprint: $target_fp (내역: $UNIT_CONTRACT_IMPACT_REQUEST). 파일을 고친 뒤 재실행"
  [ "$mode" = apply ] || return 0
  for id in $(jq -r '(.unaffected_units // [])[]' "$UNIT_CONTRACT_IMPACT_FILE"); do
    if [[ " $optional " == *" $id "* ]]; then apply_unit_contract_impact "$id" unaffected_text_only "$target_fp"; else apply_unit_contract_impact "$id" unaffected; fi
  done
  for id in $(jq -r '(.affected_units // [])[]' "$UNIT_CONTRACT_IMPACT_FILE"); do
    if [[ " $optional " == *" $id "* ]]; then apply_unit_contract_impact "$id" affected_text_only; else apply_unit_contract_impact "$id" affected; fi
  done
  ts="$(date '+%Y%m%d-%H%M%S')"
  log "unit 계약 영향 확정 적용 — unaffected: $(jq -r '(.unaffected_units // []) | join(",")' "$UNIT_CONTRACT_IMPACT_FILE") / affected: $(jq -r '(.affected_units // []) | join(",")' "$UNIT_CONTRACT_IMPACT_FILE")${optional:+ (문구만 바뀐 unit 의 unaffected 는 워커 없는 재검증 표식 units/<id>/reverify.json)} (기록: $WORK_DIR/unit-contract-impact.used.$ts.json)"
  mv "$UNIT_CONTRACT_IMPACT_FILE" "$WORK_DIR/unit-contract-impact.used.$ts.json" || env_error "unit-contract-impact.json 소비 실패"
  mv "$UNIT_CONTRACT_IMPACT_REQUEST" "$WORK_DIR/unit-contract-impact.request.used.$ts.json" || env_error "unit-contract-impact.request.json 소비 실패"
}
# review / verify / DONE 진입 직전: 모든 unit 의 완료 체크포인트가 **현재 계약**에 대해 유효해야 한다(같은 실행 안에서 문서·결정이 바뀐 경우까지 잡는다).
require_units_contract_current() { # 다음-단계
  [ -f "$UNITS_MANIFEST_LOCK" ] || return 0
  all_units_done && return 0
  stop_need_user UNIT_CONTRACT_STALE "$1 진입 전 검사: 구현 단위 완료 체크포인트가 현재 계약(문서 절·사용자 결정·unit JSON)에 대해 전부 유효하지 않다 — 이전 완료·승인을 재사용하지 않는다. 그대로 재실행하면 러너가 합의 상태를 다시 확인한 뒤 첫 stale unit 부터 변경 계약으로 워커를 돌린다(자동 원복 없음)"
}

# 기준 계약 → 현재 계약에서 바뀐 레코드 ID/필드와 전역 키(closure diff 표시, 판정 없음). gap 연결은 보지 않는다.
contract_impact_changed_blocks() { # unit-id
  local dir; dir="$(unit_contract_dir "$1")"
  [ -f "$dir/baseline/local.json" ] || return 1
  unit_contract_current "$1" || return 1   # 상태 판정은 subshell 에서 돌았다 — 현재 closure 경로(UC_DIR)를 이 셸에서 다시 잡는다
  feature_contract diff --closure "$dir/baseline" "$UC_DIR" \
    | jq -r '[(.local[] | "\(.id)\(.path)\(if .op == "MODIFY" then "" else "(\(.op))" end)"), (.global[] | "전역:\(.)")] | join(" / ")'
}
contract_impact_spread() { # contract.json → 확산 절(안내) / decision-spread 의 종료 코드(2 = IMPL 형식이 아님, 1 = 환경) — 실패하면 출력 없음
  local spread
  spread="$(contract_decision_spread "$1" 2>/dev/null)" || return
  echo "■ 결정의 참조 확산(안내 — 오류가 아니다. 여러 unit 에 걸친 결정을 고치면 아래 unit 이 함께 영향을 받는다)"
  jq -r '
    [.decisions[] | select((.direct_units | length) > 1 or (.transitive_units | length) > 0 or (.linked_points | length) > 0)
      | "  \(.id) (\(.mode)): 직접 \(.direct_units | join(", "))"
        + (if .transitive_units == [] then "" else " / 전이 " + ([.transitive_units[] | "\(.unit) (경로 \(.path | join(" → ")))"] | join(", ")) end)
        + (if .linked_points == [] then "" else " / 연결된 다른 unit 의 IMP " + ([.linked_points[] | "\(.unit) ← \(.ids | join(" "))"] | join(", ")) end)]
    | if . == [] then "  없음 — 모든 결정이 한 unit 안에 있다" else .[] end' <<< "$spread"
}
# 거부된 초안의 확산과, 시작·완료된 unit 중 closure 가 기준과 달라지는 것(잠정). contract_impact_draft_report 의 서브셸에서만 부른다 — CONTRACT_FILE 을 candidate 로 바꾼다.
contract_impact_rejected_effect() { # 임시-디렉터리 → 0 / 2 환경 오류
  local rc=0 spread id ud state blocks changed=0
  feature_contract decode "$CONTRACT_DRAFT" > "$1/candidate.json" || rc=$?
  [ "$rc" -ne 0 ] || spread="$(contract_impact_spread "$1/candidate.json")" || rc=$?
  case "$rc" in
    0) ;;
    2) echo "  결정의 참조 확산·unit 영향: 계산할 수 없음 — 초안이 IMPL 계약 형식으로 읽히지 않는다"; return 0;;
    *) return 2;;
  esac
  echo "■ 잠정 — 위 오류를 고치기 전의 초안으로 계산했다. 고치면 달라질 수 있다"
  printf '%s\n' "$spread"
  echo "■ 계약 closure 가 기준과 달라지는 시작·완료 unit(잠정 — 이대로 수용되면 재실행이나 영향 확정 대상이다)"
  CONTRACT_FILE="$1/candidate.json"
  if [ -f "$UNITS_MANIFEST_LOCK" ]; then
    for id in $(unit_ids); do
      ud="$WORK_DIR/units/$id"
      if [ -f "$ud/done.json" ]; then state="완료"
      elif [ -f "$ud/worker-before.tree" ] || [ -f "$ud/worker-result.json" ]; then state="진행 중"
      else continue; fi
      if [ ! -s "$(unit_contract_dir "$id")/baseline/local.json" ]; then blocks="비교할 기준 계약이 없다"
      elif ! unit_contract_current "$id"; then blocks="$UC_WHY"
      else
        blocks="$(contract_impact_changed_blocks "$id")" || return 2
        [ -n "$blocks" ] || continue
        blocks="바뀐 부분: $blocks"
      fi
      changed=1; echo "  $id: $state — $blocks"
    done
  fi
  [ "$changed" = 1 ] || echo "  없음"
}
# 미수용 초안(contract-draft.toon)이 있으면 '다음 일반 실행이 그 초안을 수용한 뒤'의 판정을 따로 보인다. 정본 기준 판정(contract_impact_report)과 섞지 않는다.
# 실제 수용과 같은 함수(contract_draft_accept — 같은 base·검사·기준선·소유권·DOC_GAP 입력)와 같은 보고 함수를 쓰되, 서브셸에서 정본·state·원장·초안·거부 진단·
# 초안 보관·unit 계약 렌더링 경로를 임시 사본으로 돌린다 — 실제 정본·초안·state·원장·파생물은 바뀌지 않는다.
contract_impact_draft_report() {
  [ -f "$CONTRACT_DRAFT" ] || return 0
  local ovl fid accepted=0 rc
  fid="${FEATURE_ID:-$(jq -r '.feature // empty' "$WORK_DIR/feature.json" 2>/dev/null)}"
  consensus_stage_accepted design 2>/dev/null && accepted=1   # 실제 실행처럼 수용 전 정본 기준으로 정한다
  echo
  echo "■■ 미수용 초안 기준 — $ROOT/$CONTRACT_DRAFT 를 다음 일반 실행이 수용하면(위의 판정은 정본 기준이다. 초안은 아직 계약이 아니다)"
  if contract_preflight_configured; then echo "  프로젝트 계약 preflight: NOT RUN — 미리 보기는 CONTRACT_PREFLIGHT_CMD 를 실행하지 않는다(실제 수용 직전에 실행되며, 아래 판정에 들어 있지 않다)"
  else echo "  프로젝트 계약 preflight: SKIPPED — CONTRACT_PREFLIGHT_CMD 미설정(통과가 아니다)"; fi
  ovl="$(mktemp -d "${TMPDIR:-/tmp}/feature-contract-impact-XXXXXX")" || { echo "  판정 불가 — 임시 디렉터리를 만들지 못했다"; return 0; }
  (
    cp "$CONTRACT_DRAFT" "$ovl/contract-draft.toon" || exit 2
    [ ! -f "$CONTRACT_DRAFT_BASE" ] || cp "$CONTRACT_DRAFT_BASE" "$ovl/contract-draft.base" || exit 2
    [ ! -f "$CONTRACT_FILE" ] || cp "$CONTRACT_FILE" "$ovl/feature-contract.json" || exit 2
    [ ! -f "$CONTRACT_STATE" ] || cp "$CONTRACT_STATE" "$ovl/contract-state.json" || exit 2
    [ ! -f "$DECISIONS_JOURNAL" ] || cp "$DECISIONS_JOURNAL" "$ovl/decisions.jsonl" || exit 2
    CONTRACT_DRAFT="$ovl/contract-draft.toon"; CONTRACT_DRAFT_BASE="$ovl/contract-draft.base"; CONTRACT_FILE="$ovl/feature-contract.json"
    CONTRACT_STATE="$ovl/contract-state.json"; DECISIONS_JOURNAL="$ovl/decisions.jsonl"; CONTRACT_DRAFT_REJECTION="$ovl/contract-draft.rejection.json"
    CONTRACT_DRAFTS_DIR="$ovl/contract-drafts"; UNIT_CONTRACT_RENDER_ROOT="$ovl/unit-contract"
    CONTRACT_PREFLIGHT_PREVIEW=1
    rc=0; contract_draft_accept "$fid" "$accepted" || rc=$?
    case "$rc" in
      0) contract_impact_report | sed '1d';;
      1) echo "  초안 수용 거부 — 다음 일반 실행도 같은 사유로 NEED_DOCS(CONTRACT_DRAFT_INVALID)로 멈춘다(정본 불변). 진단:"
         jq -r '.diagnostics[] | "    " + tojson' "$CONTRACT_DRAFT_REJECTION" && contract_impact_rejected_effect "$ovl" || exit 2;;
      *) exit 2;;
    esac
  ) || echo "  판정 불가 — 초안 미리 보기를 계산하지 못했다(임시 사본·계약 실행 파일 오류)"
  rm -rf "$ovl"
}

contract_impact_report() {
  local t note invalid="" id ud st blocks later seen u rerun="" confirm="" progressed="" first_rerun="" done_state=0 missing_gates=""
  local checkpoint="$WORK_DIR/review-impl.json" approval reasons="" cur_docs doc_names re_review rr_contract
  [ -f "$STATE" ] && jq -e '.status=="DONE"' "$STATE" >/dev/null 2>&1 && done_state=1
  if [ "$done_state" -eq 1 ]; then
    echo "[CONTRACT IMPACT] 읽기 전용 미리 보기 — 모델·검사 명령 0회, run-state·체크포인트 불변. 이 피처는 이미 DONE 이다($ROOT/$WORK_DIR)"
    echo "  [DONE] 일반 재실행은 합의·unit 을 다시 확인하지 않고 모델 0회로 즉시 끝난다. 아래의 '재실행하면 …'은 실제로 일어날 일이 아니라 DONE 이 아니었다면의 판정, 곧 문서 변경의 잠재적 영향이다"
  else
    echo "[CONTRACT IMPACT] 읽기 전용 미리 보기 — 모델·검사 명령 0회, run-state·체크포인트 불변. 지금 문서 상태로 재실행하면 일어날 일이다($ROOT/$WORK_DIR)"
  fi
  [ ! -f "$CONTRACT_DRAFT" ] || echo "  [초안 있음] 다음 일반 실행은 $ROOT/$CONTRACT_DRAFT 를 먼저 수용한다 — 아래는 정본 기준이고, 실제 다음 실행의 판정은 끝의 '미수용 초안 기준' 이다"
  [ -z "$IMPACT_GATE_SOURCE" ] || missing_gates="$(feature_worktree_missing_gates "$IMPACT_GATE_SOURCE" "$ROOT" | paste -sd' ' -)"
  [ -z "$missing_gates" ] || echo "  [주의] 이 worktree 에 안전 게이트 설정이 없다: $missing_gates — 미리 보기는 복사하지 않는다(일반 재실행이 원본 $IMPACT_GATE_SOURCE 에서 복사한다)"
  if [ ! -f "$CONTRACT_FILE" ]; then echo "  계약 정본 없음 — 설계 전이다. 아직 고정된 계약이 없다"; return 0; fi
  echo "■ 합의"
  for t in design impl; do
    # 단계별 다음 동작은 consensus_next_action 하나로 정한다(합의 루프와 같은 판정 — 답이 다 있는 대기 에스컬레이션은 검증자 없이 수리된다)
    case "$(consensus_next_action "$t" 2>/dev/null || echo UNDETERMINED)" in
      ACCEPTED)
        if consensus_pass_current "$t"; then note="유효(검증자 PASS) — 검증자 재호출 없음"
        elif user_escalation_resolved_current "$t"; then note="유효(사용자 수리 USER_RESOLVED) — 검증자 재호출 없음"
        else note="유효(사용자가 해결한 gap 의 반영) — 검증자 재호출 없음"; fi;;
      RESOLVES_WITHOUT_VALIDATOR) note="사용자 결정 대기 에스컬레이션($(user_escalation_field "$t" '.reason'))의 모든 blocker 에 답이 있고 전제·문서 반영이 맞다 → 재실행하면 검증자·디자이너 없이 사용자 수리(USER_RESOLVED)로 넘어간다(검증자 재호출 없음)";;
      TECHNICAL_STOP) note="$(consensus_technical_report "$t")";;
      WAITS_FOR_ANSWERS) note="사용자 결정 대기 에스컬레이션($(user_escalation_field "$t" '.reason')) — 답 없는 blocker($(user_escalation_unanswered "$t" | paste -sd, -))가 있거나 결정이 $t 절에 반영되지 않았다 → 재실행하면 모델 호출 없이 다시 멈춘다";;
      GAP_PATH) note="구현 후 gap 대기 중($(doc_gap_next_step)) — gap 경로가 먼저다(검증자 재호출 없음). gap 답·approach DEC 동기화 밖의 변경은 그 경로에서 거부된다";;
      NOT_STARTED) note="아직 합의 전";;
      RESUME_ROLE_UNDETERMINED) note="합의 진행 중(디자이너 차례의 체크포인트) → 재실행하면 $t 합의를 이어 간다(유료 호출). 첫 역할(디자이너 또는 검증자)은 다음 실행이 리뷰·문서 지문으로 정한다"; invalid="$invalid$t ";;
      VALIDATOR) note="무효 — 합의 입력(문서 전체·이 단계의 사용자 결정·conventions)이 PASS 당시와 다르거나 에스컬레이션 전제가 깨졌다 → 재실행하면 $t 검증자부터 다시 돈다(유료 호출)"; invalid="$invalid$t ";;
      *) note="판정 불가 — 다음 일반 실행이 정한다";;
    esac
    echo "  $t: $note"
  done
  echo "■ 리뷰 승인"
  if [ ! -f "$checkpoint" ] || ! jq -e '.next_step=="APPROVE"' "$checkpoint" >/dev/null 2>&1; then
    approval=none; echo "  승인 없음 — 저장된 구현 리뷰 승인이 없다"
  elif impl_approval_current; then
    approval=valid; echo "  유효 — 코드·계약 문서·계약 버전이 승인 당시와 같다(리뷰어 재호출 없음)"
  else
    approval=invalid
    jq -e --argjson v "$REVIEWER_CONTRACT_VERSION" --argjson cv "$REVIEW_CHECKPOINT_VERSION" --argjson kv "$REVIEW_CHECKER_VERSION" \
      '.version==$cv and .contract_version==$v and .checker_version==$kv' "$checkpoint" >/dev/null 2>&1 || reasons="계약·검사기 버전 다름"
    [ "$(jq -r '.worktree_fingerprint // ""' "$checkpoint")" = "$(compute_approval_fingerprint 2>/dev/null)" ] || reasons="$reasons${reasons:+ ; }코드(승인 지문) 변경"
    if ! review_approval_docs_current "$checkpoint"; then
      cur_docs="$(review_attempt_docs_json "$WORK_DIR/reviews/impl-attempt-$(printf '%02d' "$(jq -r '.attempt // 0' "$checkpoint")")" approval)" || cur_docs='{}'
      doc_names="$(jq -r --argjson b "$cur_docs" '(.contract_docs_sha256 // {}) as $a | [($a + $b) | keys[] | select($a[.] != $b[.])] | join(", ")' "$checkpoint")"
      reasons="$reasons${reasons:+ ; }계약 문서 변경: $doc_names"
    fi
    echo "  무효 — ${reasons:-승인 기록 불일치} → 재실행하면 리뷰어가 새 attempt 로 다시 돈다(유료 호출)"
  fi
  echo "  최종 테스트·린트는 성공 캐시가 없다 — 리뷰 승인 뒤 매번 다시 돈다"
  echo "■ 리뷰 결정(--review-resolution — 계약 입력이 아니다: 합의·unit 계약 지문에 들어가지 않아 검증자 재합의·영향 확정·unit 재실행을 부르지 않는다)"
  if [ -f "$REVIEW_ESCALATION" ]; then
    echo "  에스컬레이션 $(review_escalation_field '.escalation_id') ($(review_escalation_field '.reason'), attempt $(review_escalation_field '.attempt') round $(review_escalation_field '.round')): 상태 $(review_escalation_step)"
    rr_contract="$(review_escalation_drift contract | paste -sd, -)"
    [ -z "$rr_contract" ] || echo "    에스컬레이션 이후 바뀐 계약 입력: $rr_contract — 리뷰 결정이 아니라 계약 변경이다(위 합의·unit 판정이 그대로 적용된다)"
  fi
  if [ -s "$REVIEW_RESOLUTIONS" ]; then
    jq -r '"  #\(.seq) \(.escalation_id): \(.outcome) — " + ([.resolutions[] | "\(.issue_id)=\(.action)"] | join(", "))' "$REVIEW_RESOLUTIONS"
  elif [ ! -f "$REVIEW_ESCALATION" ]; then echo "  없음"; fi
  echo "  측정 결과·관찰·진행 메모는 합의 문서가 아닌 별도 파일(예: $WORK_DIR/notes.md — 어떤 지문에도 들어가지 않는다)에 적는다"
  if [ "$(contract_stage)" = IMPL ]; then
    contract_impact_spread "$CONTRACT_FILE" || echo "■ 결정의 참조 확산: 계산할 수 없음 — 정본 형식 또는 계약 실행 파일 오류"
  fi
  if [ ! -f "$UNITS_MANIFEST_LOCK" ] && ! units_manifest_present; then
    echo "■ 구현 단위: 없음 — 워커 진입 전이다. 문서 수정은 unit 재실행을 일으키지 않는다"; return 0
  fi
  if [ ! -f "$UNITS_MANIFEST_LOCK" ] && ! units_progressed; then echo "■ 구현 단위: 워커 진입 전(lock 없음) — 진행된 unit 이 없어 문서 수정은 unit 재실행을 일으키지 않는다"; return 0; fi
  if [ -f "$UNITS_MANIFEST_LOCK" ]; then
    echo "■ 구현 단위 ($(basename "$UNITS_MANIFEST_LOCK") 순서)"
  else
    echo "■ 구현 단위 ($(basename "$UNITS_MANIFEST_FILE") 순서 — lock 재확정 대기: 다음 워커 진입이 이 목록으로 lock 을 다시 확정한다)"
  fi
  if [ -f "$UNITS_MANIFEST_LOCK" ] && units_manifest_present && ! cmp -s "$UNITS_MANIFEST_FILE" "$UNITS_MANIFEST_LOCK"; then
    echo "  [주의] implementation-units.json 이 워커 진입 때 확정한 lock 과 다르다 → 재실행하면 UNITS_MANIFEST_CHANGED 로 멈춘다(아래는 lock 기준)"
  fi
  for id in $(unit_ids); do
    ud="$WORK_DIR/units/$id"
    if ! { [ -f "$ud/done.json" ] || [ -f "$ud/worker-before.tree" ] || [ -f "$ud/worker-result.json" ]; }; then
      if unit_contract_current "$id"; then echo "  $id: 미시작 — 현재 문서로 처음 실행된다(문서 변경으로 다시 드는 비용 없음)"
      else echo "  $id: 미시작 — 계약 closure 를 현재 정본에서 만들 수 없다($UC_WHY) → 워커 호출 전에 멈춘다"; fi
      continue
    fi
    progressed="$progressed$id "
    if [ ! -f "$ud/done.json" ]; then
      if unit_worker_contract_current "$id" "$ud"; then echo "  $id: 진행 중 — 워커가 받은 계약 그대로다. 이어서 실행된다"
      else echo "  $id: 진행 중 — 워커가 받은 계약과 현재 계약이 다르다 → 변경 계약으로 워커 턴을 다시 돈다(워커 호출)"; rerun="$rerun$id "; [ -n "$first_rerun" ] || first_rerun="$id"; fi
      continue
    fi
    st="$(unit_contract_status "$id")"
    if unit_done_valid "$id"; then
      if [ "$st" = CURRENT ]; then echo "  $id: 완료 유지 — 계약 그대로(워커 0회)"
      else echo "  $id: 완료 유지 — 달라진 절은 사용자가 해결한 gap 의 반영으로 확인된다(워커 0회)"; fi
      continue
    fi
    case "$st" in
      IMPACT_REQUIRED) confirm="$confirm$id "
        echo "  $id: 완료 — 전역 입력(conventions 계약 내용·unit 에 결속되지 않은 사용자 결정·계약 버전)만 바뀌었다 → UNIT_CONTRACT_IMPACT_REQUIRED: 사용자가 영향 여부를 확정해야 한다(모델 0회로 멈춘다)";;
      NO_BASELINE) confirm="$confirm$id "
        echo "  $id: 완료 — 계약 스냅샷이 없는 과거 산출물 → UNIT_CONTRACT_IMPACT_REQUIRED: 사용자가 영향 여부를 확정해야 한다";;
      UNRESOLVED) confirm="$confirm$id "; unit_contract_current "$id" || true
        echo "  $id: 완료 — 계약 closure 를 현재 정본에서 만들 수 없다($UC_WHY) → UNIT_CONTRACT_IMPACT_REQUIRED: 정본의 unit 레코드를 복구해야 한다";;
      *) rerun="$rerun$id "; [ -n "$first_rerun" ] || first_rerun="$id"
        blocks="$(contract_impact_changed_blocks "$id" 2>/dev/null)" || blocks=""
        echo "  $id: 완료였지만 계약이 바뀌었다 → 재실행하면 변경 계약으로 워커 턴 + targeted test 를 다시 돈다(워커 호출)"
        echo "      바뀐 부분: ${blocks:-(특정하지 못함 — 완료 기록의 spec·형식 불일치일 수 있다)}"
        if unit_contract_text_only "$id" >/dev/null; then
          echo "      문구 필드만 바뀌었다(텍스트만 — 확정 가능): 사용자가 답 템플릿의 unaffected_units 에 넣으면 워커 없이 unit 검사·targeted test 를 다시 돌려 통과할 때만 완료를 유지한다. 넣지 않거나 실패하면 위와 같이 워커로 다시 돈다"
        else
          echo "      문구 필드만의 변경이 아니다(테스트 기대·fixture·targeted_test·changes·symbols·참조 등) — 영향 확정 대상이 아니고 위와 같이 다시 돈다"
        fi
        echo "      되돌릴 원문: $(unit_contract_dir "$id")/baseline/local.json (closure 레코드를 이 내용과 같게 되돌리면 완료 체크포인트가 그대로 쓰인다)";;
    esac
  done
  if [ -n "$first_rerun" ]; then
    later=""; seen=0
    for u in $(unit_ids); do
      if [ "$seen" -eq 1 ] && [ -f "$WORK_DIR/units/$u/done.json" ]; then later="$later$u "; fi
      [ "$u" != "$first_rerun" ] || seen=1
    done
    [ -z "$later" ] || echo "  [사슬] $first_rerun 뒤에 완료된 unit(${later% })이 있다 → 워커를 부르기 전에 UNIT_CHECKPOINT_CHAIN_STALE 로 멈춘다. 계약 적용·재합의 뒤 별도 승인된 사슬 복구 계획을 확인한다. 자동 원복·기록 삭제 없음"
  fi
  local impact_tmpl
  impact_tmpl="$(units_contract_preflight preview 2>/dev/null)" || impact_tmpl=""
  if [ -n "$impact_tmpl" ]; then
    echo "■ 영향 확정 답 템플릿 — 옵션 없는 일반 실행 전에 $WORK_DIR/unit-contract-impact.json 으로 쓴다(target_fingerprint 는 지금 계약의 값이다)"
    echo "  unit-contract-impact.json 템플릿: $(jq -c '.template' <<< "$impact_tmpl")"
    echo "  반드시 둘 중 한 목록에 넣을 unit: $(jq -r 'if (.required_units | length) == 0 then "없음" else (.required_units | join(", ")) end' <<< "$impact_tmpl")"
    echo "  넣을 수 있는 문구만 바뀐 unit(unaffected = 워커 없는 재검증, 빼거나 affected = 종전대로 재실행): $(jq -r 'if (.optional_units | length) == 0 then "없음" else ([.optional_units[] | "\(.id)(" + ([.changes[] | "\(.id)\(.path)"] | join(", ")) + ")"] | join(" / ")) end' <<< "$impact_tmpl")"
  fi
  echo "■ 고치면 비용이 드는 곳"
  echo "  계약 정본: request·design 절은 design 과 impl, implementation·approach·units 절은 impl 합의의 입력이다 — 어느 unit 도 참조하지 않는 레코드의 문장 하나도 그 단계 검증자 재합의를 부른다"
  if [ -n "$progressed" ]; then
    echo "  진행된 unit 의 closure 레코드(한 필드라도 바뀌면 그 unit 이 다시 실행된다):"
    for id in $progressed; do
      if unit_contract_current "$id"; then echo "    $(jq -r '[.unit.id] + [.records[].id] + [.decisions[].id] | join(" ")' "$UC_DIR/local.json")  ← $id"
      else echo "    (closure 를 만들 수 없음: $UC_WHY)  ← $id"; fi
    done
    echo "  전역 입력(conventions 계약 내용·어느 unit 에도 결속되지 않은 USER_DECISION): 바뀌면 완료 unit 마다 사용자의 영향 확정이 필요하다"
  fi
  if [ "$approval" = none ]; then re_review="승인 전"
  elif [ "$approval" = invalid ] || [ -n "$rerun" ]; then re_review="있음"
  else re_review="없음"; fi
  echo "■ 요약: 검증자 재합의 ${invalid:-없음 }/ 워커 재실행 unit ${rerun:-없음 }/ 사용자 영향 확정 필요 unit ${confirm:-없음} / 리뷰 재호출 $re_review"
  if [ "$done_state" -eq 1 ] && { [ -n "$invalid$rerun$confirm" ] || [ "$approval" = invalid ]; }; then
    echo "  [DONE] 위 항목은 잠재적 영향이다 — run-state 가 DONE 이라 일반 재실행은 이 가운데 아무것도 다시 돌리지 않는다(모델 0회). 즉 지금의 문서 변경은 재실행으로 구현에 반영되지 않고, 완료된 구현은 변경 전 문서를 기준으로 한다. 의도한 변경이 아니면 문서를 원문으로 되돌린 뒤 이 명령으로 다시 확인한다. 변경을 구현에 반영해야 하면 러너가 DONE 을 스스로 풀지 않으므로 위 범위를 사용자에게 알리고 결정을 받는다"
  elif [ "$done_state" -eq 1 ]; then
    echo "  [DONE] 문서는 완료 당시 계약 그대로다 — 일반 재실행도 모델 0회로 즉시 끝난다"
  elif [ -n "$invalid$rerun$confirm" ]; then
    echo "  워커가 코드를 다시 고치면 전체 리뷰(리뷰어 호출)와 최종 테스트도 다시 지난다. 의도한 계약 변경이 아니면 문서를 원문으로 되돌린 뒤 이 명령으로 다시 확인한다. 의도한 변경이면 위 재실행 범위를 사용자에게 알리고 결정을 받은 뒤 재실행한다"
  else
    echo "  지금 재실행해도 문서 변경 때문에 다시 드는 모델 호출은 없다"
  fi
}
