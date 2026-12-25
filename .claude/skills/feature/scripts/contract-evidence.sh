#!/usr/bin/env bash
# =============================================================
# .claude/skills/feature/scripts/contract-evidence.sh
# 계약 변경 영향 근거(contract-evidence.json) — 계약이 바꾸는 경로·이름·문구를 저장소에서 글자 그대로 찾아, 그것을 적은 테스트·검사·고정값 파일을 앞뒤 줄과 함께 보인다
# fast-check.sh 가 source 한다(함수 정의만 — source 시점 부작용·새 전역 없음). 직접 실행하지 않는다.
# 전제 전역: CONTRACT_EVIDENCE_VERSION·CONTRACT_EVIDENCE_FILE·CONTRACT_EVIDENCE_TERMS_FILE·CONTRACT_EVIDENCE_ERROR·CONTRACT_EVIDENCE_REUSED(fast-check.sh 가 정한다).
# 참고 정보일 뿐 판정이 아니다 — 어떤 게이트·합의 지문·unit closure·native 입력 지문도 이 파일을 읽지 않는다. 모델·검사·테스트 명령 0회.
# =============================================================

# 선언된 검사 경로(계약 작성 계획의 policy_paths·command_files 와 같은 규칙). 계획 파일을 읽지 않는다 — 계획은 만들지 않는 반환이 있고, 여기서 새로 쓰면 그 반환에 계획이 생긴다.
_contract_evidence_declared() { # tree → JSON 배열
  local tree="$1" name policy rows="" row
  for name in UNIT_CHECK FAST_CHECK RISK_VERIFY TEST LINT CONTRACT_PREFLIGHT; do
    policy="${name}_POLICY_PATHS"; [ "$name" != CONTRACT_PREFLIGHT ] || policy=""
    row="$(_contract_plan_check "${name}_CMD" 0 "" "$tree" "$policy")" || return 1
    rows="$rows$row"$'\n'
  done
  printf '%s' "$rows" | jq -sc '[.[] | .policy_paths[]?.path, .command_files[]?] | unique'
}
# 검색어: 계약 JSON 의 경로·이름 + 작성자가 쓴 선택 파일. 초안은 형식 검사를 통과하기 전일 수 있어 자료형이 다른 값은 건너뛴다(형식 오류는 수용 검사가 알린다).
_contract_evidence_terms() { # contract-json-file terms-file → {changes, terms:[{term, origin[], searched_in, skipped}]}
  jq -n --slurpfile c "$1" --rawfile extra "$2" '
    def term($id; $field): strings | select(. != "") | {term: ., origin: "\($id).\($field)"};
    def evidence: .id as $id | .evidence? | arrays | .[] | objects | (.path | term($id; "evidence.path")), (.symbol | term($id; "evidence.symbol"));
    def records(f): [f | arrays | .[] | objects];
    ($c[0] | objects) as $k
    | records($k.implementation?.points?) as $points
    | {changes: [$points[] | .changes? | arrays | .[] | objects | .path | strings] | unique,
       terms: ([ ($points[] | .id as $id
                   | (.changes? | arrays | .[] | objects | .path | strings
                       | term($id; "changes.path"), (. as $p | rtrimstr("/") | split("/") | last | select(. != $p) | term($id; "changes.basename")),
                         (rtrimstr("/") | split("/") as $s | range(1; $s | length) | $s[:.] | join("/") | term($id; "changes.directory"))),
                     (.symbols? | arrays | .[] | objects | .name | term($id; "symbols.name"))),
                 ((records($k.design?.contracts?), $points, records($k.approach?.decisions?))[] | evidence),
                 ($extra | split("\n")[] | sub("^\\s+"; "") | sub("\\s+$"; "") | select(. != "" and (startswith("#") | not)) | {term: ., origin: "terms-file"}) ]
               | group_by(.term)
               | map({term: .[0].term, origin: (map(.origin) | unique)}
                   | .searched_in = (if all(.origin[]; endswith(".changes.directory")) then "declared-check-paths" else "repository" end)
                   | (if any(.origin[]; . == "terms-file") then 2 elif .searched_in == "declared-check-paths" then 3 else 4 end) as $min
                   | .skipped = (if .term | test("[\u0000-\u001f]") then "contains a control character"
                                 elif (.term | length) < $min then "shorter than \($min) characters" else null end)))}'
}
# git grep 의 줄(stdin: 경로\001줄번호\001본문) → "H 용어 순위 in-changes 줄 앞잘림 뒤잘림 조각 경로" / "T 용어 전체-적중 파일-수 긴-용어에-적은-줄" (탭 구분).
# 용어마다 순위별 20건, 파일마다 3건까지만 낸다(전체 수는 센다) — 한 파일이나 흔한 이름이 자리를 다 쓰지 않게.
# 디렉터리에서만 나온 용어(searched_in declared-check-paths)는 선언된 검사 경로 밖에서는 없는 것으로 본다 — 세지도, 더 짧은 용어를 가리지도 않는다.
_contract_evidence_match() { # patterns declared changes searched-in
  LC_ALL=C awk -v pats="$1" -v decl="$2" -v chg="$3" -v scopes="$4" '
    function under(path, x) { return path == x || index(path, (x ~ /\/$/ ? x : x "/")) == 1 }
    BEGIN {
      while ((getline l < pats) > 0) t[++n] = l
      while ((getline l < scopes) > 0) declonly[++sn] = (l == "declared-check-paths")
      while ((getline l < decl) > 0) d[++dn] = l
      while ((getline l < chg) > 0) c[++cn] = l
      for (i = 1; i <= n; i++) for (j = 1; j <= n; j++) if (i != j && index(t[j], t[i])) longer[i] = longer[i] " " j
    }
    {
      a = index($0, "\001"); path = substr($0, 1, a - 1); rest = substr($0, a + 1)
      b = index(rest, "\001"); line = substr(rest, 1, b - 1); text = substr(rest, b + 1)
      if (!a || !b || line !~ /^[0-9]+$/) { bad = 1; exit }
      if (path != last) {
        last = path; rank = 1; inchg = 0
        for (i = 1; i <= cn; i++) if (under(path, c[i])) { inchg = 1; rank = 2 }
        for (i = 1; i <= dn; i++) if (under(path, d[i])) rank = 0
      }
      for (i = 1; i <= n; i++) at[i] = (rank && declonly[i]) ? 0 : index(text, t[i])
      for (i = 1; i <= n; i++) {
        if (!at[i]) continue
        m = split(longer[i], over, " "); covered = 0
        for (j = 1; j <= m; j++) if (at[over[j]]) covered = 1
        if (covered) { under_longer[i]++; continue }
        total[i]++
        if (++perfile[i, path] == 1) files[i]++
        if (perfile[i, path] > 3 || ++perrank[i, rank] > 20) continue
        from = at[i] - 80; if (from < 1) from = 1
        snip = substr(text, from, 400); gsub(/[\t\r]/, " ", snip)
        printf "H\t%d\t%d\t%d\t%d\t%d\t%d\t%s\t%s\n", i, rank, inchg, line, (from > 1), (from + 400 <= length(text)), snip, path
      }
    }
    END { if (bad) exit 3; for (i = 1; i <= n; i++) printf "T\t%d\t%d\t%d\t%d\n", i, total[i] + under_longer[i], files[i], under_longer[i] }'
}
_contract_evidence_context() { # stdin: "id 줄 경로"(탭 구분, 경로·줄 순) → "id B|A 조각"
  LC_ALL=C awk '
    function snip(s) { gsub(/[\t\r]/, " ", s); return substr(s, 1, 400) }
    { a = index($0, "\t"); id = substr($0, 1, a - 1); rest = substr($0, a + 1); b = index(rest, "\t"); line = substr(rest, 1, b - 1) + 0; path = "./" substr(rest, b + 1)
      if (path != cur) { if (cur != "") close(cur); cur = path; read = 0; split("", buf) }
      while (read < line + 1 && (getline l < cur) > 0) buf[++read] = snip(l)
      if (line > 1) printf "%s\tB\t%s\n", id, buf[line - 1]
      if (read > line) printf "%s\tA\t%s\n", id, buf[line + 1] }'
}
# $CONTRACT_EVIDENCE_FILE 을 만든다. 대상 계약은 초안이 있으면 초안(다음에 수용될 계약), 없으면 정본이고, 둘 다 없으면 용어 파일만 쓴다.
# canonical 을 주면 남은 초안이 있어도 정본만 본다 — 검증자가 판정하는 계약은 정본이다.
# 같은 입력(작업 트리·용어·선언 경로)이면 다시 찾지 않는다(CONTRACT_EVIDENCE_REUSED=1). 반환 1 = 만들 수 없다(CONTRACT_EVIDENCE_ERROR) — 있던 파일은 그대로 둔다.
contract_evidence_prepare() { # [canonical]
  local tmp rc=0
  CONTRACT_EVIDENCE_ERROR=""; CONTRACT_EVIDENCE_REUSED=0
  [ -d "$WORK_DIR" ] || { CONTRACT_EVIDENCE_ERROR="산출물 디렉터리가 없다($WORK_DIR)"; return 1; }
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/feature-contract-evidence-XXXXXX" 2>/dev/null)" || { CONTRACT_EVIDENCE_ERROR="임시 디렉터리를 만들지 못했다"; return 1; }
  _contract_evidence_build "$tmp" "${1:-}" 2> "$tmp/stderr" || { rc=1; CONTRACT_EVIDENCE_ERROR="${CONTRACT_EVIDENCE_ERROR:-원인 불명}$(sed -n '1s/^/ — /p' "$tmp/stderr")"; }
  rm -rf "$tmp"
  return "$rc"
}
_contract_evidence_build() { # 임시-디렉터리 [canonical]
  local tmp="$1" out="$CONTRACT_EVIDENCE_FILE" root tree source=none sha="" key binding st
  root="$(cd "$(git rev-parse --show-toplevel)" && pwd -P)" || { CONTRACT_EVIDENCE_ERROR="worktree 루트를 확인할 수 없다"; return 1; }
  tree="$(snapshot_worktree_tree)" || { CONTRACT_EVIDENCE_ERROR="작업 트리 스냅샷 실패"; return 1; }
  if [ "$2" != canonical ] && [ -f "$CONTRACT_DRAFT" ]; then
    source=draft
    feature_contract decode "$CONTRACT_DRAFT" > "$tmp/contract.json" 2>/dev/null || { CONTRACT_EVIDENCE_ERROR="초안을 읽을 수 없다($CONTRACT_DRAFT) — 형식을 고친 뒤 --contract-impact 로 다시 본다"; return 1; }
  elif [ -f "$CONTRACT_FILE" ]; then
    source=canonical
    cp "$CONTRACT_FILE" "$tmp/contract.json" || { CONTRACT_EVIDENCE_ERROR="정본을 읽지 못했다($CONTRACT_FILE)"; return 1; }
  else printf '{}' > "$tmp/contract.json"; fi
  [ "$source" = none ] || sha="$(contract_file_sha "$tmp/contract.json")" || { CONTRACT_EVIDENCE_ERROR="계약 지문 계산 실패"; return 1; }
  if [ -f "$CONTRACT_EVIDENCE_TERMS_FILE" ]; then cp "$CONTRACT_EVIDENCE_TERMS_FILE" "$tmp/extra" || { CONTRACT_EVIDENCE_ERROR="용어 파일을 읽지 못했다($CONTRACT_EVIDENCE_TERMS_FILE)"; return 1; }
  else : > "$tmp/extra"; fi
  _contract_evidence_terms "$tmp/contract.json" "$tmp/extra" > "$tmp/terms.json" || { CONTRACT_EVIDENCE_ERROR="검색어 목록 구성 실패"; return 1; }
  _contract_evidence_declared "$tree" > "$tmp/declared.json" || { CONTRACT_EVIDENCE_ERROR="선언된 검사 경로 목록 구성 실패"; return 1; }
  binding="$(jq -nc --arg root "$root" --arg src "$source" --arg sha "$sha" --arg tree "$tree" \
    '{worktree: $root, contract_source: $src, contract_sha256: (if $sha == "" then null else $sha end), snapshot_tree: $tree}')" \
    && key="$(jq -cS --argjson v "$CONTRACT_EVIDENCE_VERSION" --arg tree "$tree" --slurpfile d "$tmp/declared.json" '{version: $v, tree: $tree, declared: $d[0], input: .}' "$tmp/terms.json" | sha256_stdin)" \
    || { CONTRACT_EVIDENCE_ERROR="입력 지문 계산 실패"; return 1; }
  if [ -f "$out" ] && [ "$(jq -r 'select(.kind == "contract-evidence") | .cache_key' "$out" 2>/dev/null)" = "$key" ]; then
    CONTRACT_EVIDENCE_REUSED=1
    jq -e --argjson b "$binding" '.binding == $b' "$out" > /dev/null && return 0
    jq --argjson b "$binding" '.binding = $b' "$out" > "$out.tmp" && mv "$out.tmp" "$out" || { CONTRACT_EVIDENCE_ERROR="근거 파일 기록 실패: $out"; return 1; }
    return 0
  fi
  jq -r '.terms[] | select(.skipped == null) | .term' "$tmp/terms.json" > "$tmp/patterns" && jq -r '.terms[] | select(.skipped == null) | .searched_in' "$tmp/terms.json" > "$tmp/searched-in" && jq -r '.[]' "$tmp/declared.json" > "$tmp/declared" && jq -r '.changes[]' "$tmp/terms.json" > "$tmp/changes" \
    || { CONTRACT_EVIDENCE_ERROR="검색 입력 기록 실패"; return 1; }
  : > "$tmp/rows"
  if [ -s "$tmp/patterns" ]; then
    git grep -n -I -F -z --untracked --no-recurse-submodules --no-color --no-column -f "$tmp/patterns" -- . ":(exclude)$WORK_DIR" \
      | LC_ALL=C tr '\0' '\001' | _contract_evidence_match "$tmp/patterns" "$tmp/declared" "$tmp/changes" "$tmp/searched-in" > "$tmp/rows"
    st="${PIPESTATUS[*]}"
    case "$st" in "0 0 0"|"1 0 0") ;; *) CONTRACT_EVIDENCE_ERROR="저장소 검색 실패(git grep·정리 종료 코드 $st)"; return 1;; esac   # git grep 1 = 적중 없음
  fi
  # 전체 200건: 선언된 검사 경로를 먼저, 그다음 용어마다 돌아가며 한 건씩 고른다 — 앞 용어가 자리를 다 쓰지 않게
  jq -Rnc '[inputs | select(startswith("H\t")) | split("\t")
      | {t: (.[1] | tonumber), rank: (.[2] | tonumber), in_changes: (.[3] == "1"), line: (.[4] | tonumber), cut: [.[5] == "1", .[6] == "1"], text: .[7], path: (.[8:] | join("\t"))}]
    | [group_by(.t)[] | sort_by(.rank) | .[:20] | to_entries[] | .value + {n: .key}]
    | sort_by(.rank != 0, .n, .t) | .[:200] | sort_by(.path, .line) | to_entries | map(.value + {id: .key})' "$tmp/rows" > "$tmp/hits.json" \
    && jq -r '.[] | "\(.id)\t\(.line)\t\(.path)"' "$tmp/hits.json" | _contract_evidence_context > "$tmp/context" \
    || { CONTRACT_EVIDENCE_ERROR="적중 줄 정리 실패"; return 1; }
  jq -n --argjson v "$CONTRACT_EVIDENCE_VERSION" --arg key "$key" --argjson binding "$binding" --arg wd "$WORK_DIR" --arg tf "$CONTRACT_EVIDENCE_TERMS_FILE" \
    --slurpfile in "$tmp/terms.json" --slurpfile declared "$tmp/declared.json" --slurpfile hits "$tmp/hits.json" --rawfile rows "$tmp/rows" --rawfile ctx "$tmp/context" '
    def clean: gsub("^\ufffd+|\ufffd+$"; "") | if length > 200 then .[:200] + "…" else . end;
    (reduce ($ctx | split("\n")[] | select(. != "") | split("\t")) as $r ({}; .[$r[0]][$r[1]] = ($r[2] | clean))) as $around
    | (reduce ($rows | split("\n")[] | select(startswith("T\t")) | split("\t")) as $r ({}; .[$r[1]] = {total: ($r[2] | tonumber), files: ($r[3] | tonumber), longer: ($r[4] | tonumber)})) as $count
    | ($hits[0] | group_by(.t) | map({key: (.[0].t | tostring), value: sort_by(.n)}) | from_entries) as $by
    | [$in[0].terms[] | select(.skipped == null)] as $searched
    | [$searched | to_entries[] | (.key + 1 | tostring) as $i | ($by[$i] // []) as $h | ($count[$i] // {total: 0, files: 0, longer: 0}) as $c
        | {term: .value.term, origin: .value.origin, searched_in: .value.searched_in, total_hits: $c.total, listed_under_longer_term: $c.longer, total_files: $c.files, truncated: ($c.total - $c.longer - ($h | length)),
           hits: [$h[] | {path, line, link: (["declared-check-path", "text-match", "already-in-changes"][.rank]), in_changes,
             context: {before: $around[.id | tostring].B, match: ((if .cut[0] then "…" else "" end) + (.text | clean) + (if .cut[1] then "…" else "" end)), after: $around[.id | tostring].A}}]}] as $terms
    | {version: $v, kind: "contract-evidence", advisory: true,
       note: "Advance reference information, not a verdict: literal text hits for what the contract changes. A text match alone does not make a FAIL, a DOC_GAP, a scope extension or a test exception. No hit, a truncated list or an unsearched path does not prove there is no impact. A term taken only from a directory that contains a changed path (origin changes.directory, searched_in declared-check-paths) is searched in declared_check_paths only, so a check that covers that directory without writing its name (for example one that scans the whole tree from \".\") is still not found. Contexts with the same name may mean different things — read the context before relying on a hit.",
       binding: $binding, cache_key: $key,
       terms_file: {path: $tf, optional: true},
       declared_check_paths: $declared[0],
       terms: $terms,
       skipped_terms: [$in[0].terms[] | select(.skipped != null) | {term, origin, reason: .skipped}],
       truncated: {hits: ([$terms[].truncated] | add // 0), terms: ([$terms[] | select(.truncated > 0)] | length), limits: "per term 20 hits, per term and file 3 hits, 200 hits in total; a line that also contains a longer matching term is listed there only and counted here in listed_under_longer_term"},
       not_searched: ["files ignored by git", "binary files", "submodules", $wd, "files outside declared_check_paths, for terms with searched_in declared-check-paths"]}' > "$out.tmp" && mv "$out.tmp" "$out" \
    || { CONTRACT_EVIDENCE_ERROR="근거 파일 기록 실패: $out"; return 1; }
}
contract_evidence_summary() { # → $CONTRACT_EVIDENCE_FILE 의 한 줄 요약(본문은 출력하지 않는다)
  jq -r --argjson reused "$CONTRACT_EVIDENCE_REUSED" '
    [.terms[].hits[]] as $h
    | "기준 \({draft: "초안", canonical: "정본", none: "용어 파일"}[.binding.contract_source]) · 검색어 \(.terms | length)개(제외 \(.skipped_terms | length)) · 용어별 적중 합 \([.terms[].total_hits] | add // 0)줄(표시 \($h | length) · 더 긴 용어에 적음 \([.terms[].listed_under_longer_term] | add // 0) · 잘림 \(.truncated.hits)) · 적중 없는 용어 \([.terms[] | select(.total_hits == 0)] | length)개 · 선언된 검사 경로 \([$h[] | select(.link == "declared-check-path") | .path] | unique | length)개 · changes 밖 파일 \([$h[] | select(.in_changes | not) | .path] | unique | length)개 · 참고 정보(적중 없음·잘림은 영향 없음의 증명이 아니다)"
      + (if $reused == 1 then " · unchanged" else "" end)' "$CONTRACT_EVIDENCE_FILE"
}
