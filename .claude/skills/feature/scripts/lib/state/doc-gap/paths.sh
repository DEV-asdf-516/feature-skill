#!/usr/bin/env bash
# gap이 가리키는 경로를 정규화한다.

# ---------- gap ↔ 파일 경로 (unit 연결 판정의 유일한 입력) ----------
# 후보 gap(① 현재 체크포인트의 gap — 리뷰 DOC_GAP 이거나 unit_id 가 없는 워커 미결정일 때만 ② 지금도 연결이 확인되는 prior_gaps)마다 경로를 해석한다 → JSON 배열
#   [{tag, key, prior, structured, location, paths:[저장소 상대 경로], unresolved:[{token, candidates:[…]}]}]
# · paths 가 있는 기록(신규): 그 배열만 쓴다. location/refs 는 읽지 않는다(legacy 파서를 실행하지 않는다).
# · paths 가 없는 옛 기록: **코드 위치만** 결정론적으로 해석한다(이 수정 이전에 기록된 체크포인트·prior_gaps 를 무효화하지 않기 위한 제한된 호환 경로).
#     리뷰 gap 은 원본 리뷰가 기록 당시 내용(review_sha256)으로 확인되면 그 issue 의 code_refs 배열을 쓰고(_doc_gap_legacy_code_refs), 확인되지 않으면 location 을 해석한다.
#     refs 는 읽지 않는다 — 리뷰 gap 의 refs 는 basis_refs + code_refs 라서 계약 **근거** 파일(basis)이 gap 의 코드 위치로 섞이면 무관한 unit 까지 연결된다.
#     끝의 " (설명)" 을 떼고 → " / " 와 ", " 로 파일을 나누고 → 각 조각 끝의 줄 범위(":L1-L2", ":L1-L2,L5-L9")만 뗀다. 경로 안의 ":" 를 첫 위치에서 자르지 않는다.
#     "/" 가 있는 조각은 그 경로 그대로다. basename 뿐인 조각은 **잠긴 feature-scope·units manifest 가 명시한 파일 경로 전체**(+ 저장소 루트의 같은 이름 파일)에서
#     정확히 하나와 맞을 때만 그 경로로 본다 — unit 마다 따로 맞춰 서로 다른 파일에 중복 연결하지 않고, 저장소를 검색해 추측하지도 않는다.
#     코드 위치의 조각이 0개·2개 이상과 맞으면 unresolved 로 남긴다(호출자가 DOC_GAP_LOCATION_UNRESOLVED 로 구분).
_doc_gap_path_universe() { # 잠긴 scope·manifest 가 명시한 파일 경로 전체(JSON 배열, 중복 제거)
  local fs um a='[]' b='[]'
  fs="$(feature_scope_file)"; um="$(units_manifest_file)"
  if [ -f "$fs" ]; then a="$(jq -c '[.files[]? | select(type=="string")]' "$fs" 2>/dev/null)" || a='[]'; fi
  if [ -f "$um" ]; then b="$(jq -c '[.units[]?.scope.files[]? | select(type=="string")]' "$um" 2>/dev/null)" || b='[]'; fi
  jq -nc --argjson a "${a:-[]}" --argjson b "${b:-[]}" '$a + $b | unique'
}
_doc_gap_root_files() { # 저장소 루트의 파일 이름(JSON 배열) — "/" 없는 조각이 루트 파일 자체일 수 있다
  local f
  { for f in "$PROJECT_ROOT"/* "$PROJECT_ROOT"/.[!.]*; do if [ -f "$f" ]; then printf '%s\n' "${f##*/}"; fi; done; } | jq -Rsc 'split("\n") | map(select(length > 0))'
}
# paths 없는 옛 리뷰 gap(현재 gap·prior_gaps) 가운데 원본 리뷰 JSON 이 기록 당시 내용 그대로인 것의 code_refs → {"<tag>":[code_refs…]}.
# 해시가 없거나 리뷰 파일이 달라졌거나 그 id 의 DOC_GAP 이 없으면 항목을 내지 않는다(호출자는 location 해석으로 돌아간다 — 지금 내용으로 사후 추정하지 않는다).
_doc_gap_legacy_code_refs() {
  local out='{}' row review rsha refs
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    review="$(jq -r '.review // ""' <<< "$row")"; rsha="$(jq -r '.sha // ""' <<< "$row")"
    [ -n "$rsha" ] && [ -f "$review" ] && [ "$(sha256_stdin < "$review")" = "$rsha" ] || continue
    refs="$(jq -c --arg k "$(jq -r '.issue // .key' <<< "$row")" '[.issues[]? | select(.id==$k and .action=="DOC_GAP") | .code_refs[]? | select(type=="string")]' "$review" 2>/dev/null)" || continue
    [ -n "$refs" ] && [ "$refs" != "[]" ] || continue
    out="$(jq -c --arg t "$(jq -r '.tag' <<< "$row")" --argjson r "$refs" '. + {($t):$r}' <<< "$out")" || return 1
  done < <(jq -c '. as $c
    | ((if .origin == "review" then [.gaps[] | {tag, key, issue, review:($c.review // ""), sha:($c.review_sha256 // ""), paths}] else [] end)
       + [(.prior_gaps // [])[] | select(.origin == "review") | {tag, key, issue, review:(.review // ""), sha:(.review_sha256 // ""), paths}])[]
    | select(((.paths | type) == "array" and (.paths | length) > 0) | not) | select((.tag | type) == "string" and (.key | type) == "string")' "$DOC_GAP_RESUME" 2>/dev/null)
  printf '%s' "$out"
}
doc_gap_links() {
  local prior universe roots code_refs
  code_refs="$(_doc_gap_legacy_code_refs)" || return 1
  prior="$(doc_gap_prior_valid_tags)" || return 1
  universe="$(_doc_gap_path_universe)" || return 1
  roots="$(_doc_gap_root_files)" || return 1
  jq -c --argjson pv "$prior" --argjson U "$universe" --argjson RF "$roots" --argjson CR "$code_refs" "$JQ_PATH_DEFS"'
    def legacy_tokens: sub("\\s+\\([^()]*\\)\\s*$"; "")
      | [ splits("\\s+/\\s+") | splits(",\\s+") | gsub("^\\s+|\\s+$"; "")
          | select(length > 0 and (test("^L?[0-9]+(-L?[0-9]+)?$") | not)) | strip_line_ranges | select(length > 0) ];
    def resolve: . as $t
      | if ($t | canonical_path | not) then {token:$t, candidates:[]}
        elif ($t | contains("/")) or (($U | index($t)) != null) then {path:$t}
        else ([($U[] | select((split("/") | last) == $t)), ($RF[] | select(. == $t))] | unique) as $c
          | if ($c | length) == 1 then {path:$c[0]} else {token:$t, candidates:$c} end
        end;
    def link($prior):
      if (.paths | type) == "array" and (.paths | length) > 0 then
        {tag, key:(.key // ""), prior:$prior, structured:true, location:(.location // ""), paths:([.paths[] | select(plain_file_path)] | unique), unresolved:[]}
      else ((.location // "") | if type == "string" then . else "" end) as $raw
        | ($CR[.tag // ""] // []) as $cr
        | (if ($cr | length) > 0 then [$cr[] | code_ref_path | select(length > 0) | resolve]   # 검증된 원본 리뷰의 code_refs(배열 그대로 — 문자열을 다시 쪼개지 않는다)
           else [$raw | select(length > 0) | legacy_tokens[] | resolve] end) as $hard
        | {tag, key:(.key // ""), prior:$prior, structured:false, location:$raw,
           paths:([$hard[] | .path // empty] | unique),
           unresolved:(if ($raw | length) > 0 and ($hard | length) == 0 then [{token:$raw, candidates:[]}] else [$hard[] | select(has("path") | not)] end)}
      end;
    [ ((if .origin == "review" or (.unit_id // "") == "" then .gaps else [] end)[] | link(false)),
      ((.prior_gaps // [])[] | select(.tag as $t | $pv | index($t) != null) | link(true)) ]' "$DOC_GAP_RESUME"
}
