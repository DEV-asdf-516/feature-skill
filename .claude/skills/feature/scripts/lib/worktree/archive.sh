#!/usr/bin/env bash
# 반영 기록의 보관 형식을 관리한다.

FEATURE_FINALIZE_VERSION=2      # 2: APPLYING·APPLY_INCOMPLETE 상태, merge_verification(병합 결과 M 검사 증거)

feature_finalize_archive_dir() { printf '%s/%s/archive/worktree/%s' "$1" "$WORK_DIR" "$2"; }   # source-root id
# 가장 최근 finalize 기록(finalize.json) 경로. 없으면 1.
feature_finalize_latest_record() { # source-root id
  local f; f="$(ls -1d "$(feature_finalize_archive_dir "$1" "$2")"/*/finalize.json 2>/dev/null | sed 's|/finalize\.json$||' | sort | tail -1)"
  [ -n "$f" ] && printf '%s/finalize.json' "$f"
}
# 원본이 될 수 있는 working tree(물리 경로, 한 줄에 하나) — main 이 먼저, 그다음 지금 있는 연결된 worktree. cwd 의 저장소 기준
feature_origin_roots() {
  local list path
  feature_main_root || return 1
  list="$(git worktree list --porcelain)" || return 1
  while IFS= read -r path; do
    [ ! -d "$path" ] || (cd "$path" && pwd -P) || return 1
  done <<< "$(sed -n 's/^worktree //p' <<< "$list" | sed 1d)"
}
feature_finalize_archives() { # origin-root id → stdout: 그 원본에 있는 그 피처의 archive 디렉터리. 최신이 먼저
  { ls -1d "$(feature_finalize_archive_dir "$1" "$2")"/*/ 2>/dev/null || true; } | sed 's|/$||' | sort -r
}
feature_finalize_record_check() { # origin-root id archive-dir → 0 쓸 수 있는 기록 / 1 stdout: 쓸 수 없는 까닭
  local rec="$3/finalize.json" fields feature_ok has_source source bound
  [ -f "$rec" ] || { echo "finalize.json 이 없다"; return 1; }
  fields="$(jq -rs --arg id "$2" 'if length == 1 and (.[0] | type) == "object" then .[0] | .feature == $id, has("source_root"), (.source_root // "") else error("not a record") end' "$rec" 2>/dev/null)" \
    || { echo "finalize.json 을 읽을 수 없다"; return 1; }
  { read -r feature_ok; read -r has_source; IFS= read -r source; } <<< "$fields"
  [ "$feature_ok" = true ] || { echo "finalize.json 의 feature 가 $2 가 아니다"; return 1; }
  [ "$has_source" = false ] || [ -n "$source" ] || { echo "finalize.json 의 source_root 가 비어 있어 원본을 가리키지 않는다"; return 1; }
  [ -z "$source" ] || [ "$(cd "$source" 2>/dev/null && pwd -P)" = "$1" ] || { echo "finalize.json 의 원본($source)이 기록이 있는 원본과 다르다"; return 1; }
  jq -e '(.base_tree | type == "string" and . != "") and (.feature_tree | type == "string" and . != "")' "$rec" >/dev/null 2>&1 \
    || { echo "finalize.json 에 base_tree 또는 feature_tree 가 없다"; return 1; }
  [ -f "$3/feature.patch" ] && [ -r "$3/feature.patch" ] && [ -s "$3/feature.patch" ] || { echo "feature.patch 가 없거나 비었다"; return 1; }
  binding_read "$3" || { echo "RUNTIME_BINDING_INVALID: 런타임 결속을 읽을 수 없거나 archive 의 사본끼리 다르다($BINDING_SOURCE)"; return 1; }
  [ -n "$BINDING_JSON" ] || return 0
  bound="$(jq -r .origin_root <<< "$BINDING_JSON")"
  [ "$(cd "$bound" 2>/dev/null && pwd -P)" = "$1" ] || { echo "RUNTIME_BINDING_INVALID: 런타임 결속의 원본($bound)이 기록이 있는 원본과 다르다"; return 1; }
}
# finalize 된 피처의 원본을 정하고 그 원본의 최신 유효 기록을 고른다 — patch 스크립트와 진입 명령의 버전 선택이 같이 쓴다.
# 지금 working tree 에 기록이 있으면 그 원본, 없으면 기록을 가진 유일한 원본. 유효한 기록이 없어도 다른 원본으로 넘어가지 않는다.
# 반환 0 stdout: finalize.json 경로 / 2 어느 원본에도 기록이 없음 / 1 원본을 정할 수 없거나 유효한 기록이 없음. 까닭은 stderr
feature_finalize_select_record() { # id
  local id="$1" top roots root origin holders="" dir cause causes=""
  top="$(git rev-parse --show-toplevel)" && top="$(cd "$top" && pwd -P)" && roots="$(feature_origin_roots)" \
    || { echo "[FAIL] feature $id 의 원본 후보(저장소의 working tree 목록)를 읽을 수 없다" >&2; return 1; }
  while IFS= read -r root; do
    [ -z "$(feature_finalize_archives "$root" "$id")" ] || holders="$holders$root"$'\n'
  done <<< "$roots"
  holders="${holders%$'\n'}"
  [ -n "$holders" ] || { echo "[INFO] feature $id 의 finalize 기록이 이 저장소의 어느 원본에도 없다" >&2; return 2; }
  origin="$holders"
  if grep -qxF -- "$top" <<< "$holders"; then origin="$top"; fi
  case "$origin" in *$'\n'*)
    echo "[FAIL] feature $id 의 finalize 기록이 여러 원본에 있어 하나로 정할 수 없다 — 아래 원본 가운데 하나에서 실행한다:" >&2
    sed 's/^/  /' <<< "$holders" >&2
    return 1 ;;
  esac
  while IFS= read -r dir; do
    if cause="$(feature_finalize_record_check "$origin" "$id" "$dir")"; then
      [ -z "$causes" ] || printf '[WARN] 더 최근의 finalize 기록을 쓸 수 없어 건너뛴다:\n%s' "$causes" >&2
      printf '%s/finalize.json\n' "$dir"
      return 0
    fi
    causes="$causes  $dir: $cause"$'\n'
  done <<< "$(feature_finalize_archives "$origin" "$id")"
  printf '[FAIL] feature %s 의 유효한 finalize 기록이 원본 %s 에 없다 — 다른 원본이나 기본 버전으로 대신하지 않는다:\n%s' "$id" "$origin" "$causes" >&2
  return 1
}
# FINALIZED 기록의 source_after_tree 와 지금 원본 tree 가 같은가 — finalize 이후 커밋 전에 오케스트레이터가 확인한다.
# (worktree 가 있는 DONE 은 verify_approved_fingerprint, worktree 를 정리한 FINALIZED 는 이 함수.) 기록이 없거나 다르면 1.
feature_finalized_source_current() { # id [source-root]
  local id="$1" src="${2:-}" rec after now
  [ -n "$src" ] || src="$(git rev-parse --show-toplevel)" || return 1
  rec="$(feature_finalize_latest_record "$src" "$id")" || { echo "[FAIL] feature $id 의 finalize 기록 없음: $(feature_finalize_archive_dir "$src" "$id")" >&2; return 1; }
  case "$(jq -r '.status' "$rec")" in
    FINALIZED) ;;
    APPLIED_UNAPPROVED) echo "[주의] 마지막 반영은 리뷰 승인 없는 사용자 수용(APPLIED_UNAPPROVED)이다 — 미해결 issue: $(jq -r '[.acceptance.unresolved_issue_ids[]?] | join(",")' "$rec")" >&2;;
    *) echo "[FAIL] 마지막 finalize 기록이 FINALIZED 가 아님($(jq -r '.status' "$rec")): $rec" >&2; return 1;;
  esac
  after="$(jq -r '.source_after_tree // empty' "$rec")"
  now="$(cd "$src" && snapshot_worktree_tree)" || return 1
  [ "$now" = "$after" ] || { echo "[FINALIZE_STALE] finalize 이후 원본 working tree 가 바뀜 (finalize 시 $after / 지금 $now) — 승인된 상태 그대로가 아니다. 변경을 확인한 뒤 결정" >&2; return 1; }
  echo "finalize 결과와 원본 일치 — finalize 이후 변경 없음 (tree $after, 기록 $rec)"
}

# finalize.json 갱신: status + updated_at + 선택 jq 갱신식
feature_finalize_record() { # status [jq-expr]
  jq --arg status "$1" --arg now "$(date '+%FT%T%z')" ".status=\$status | .updated_at=\$now | ${2:-.}" "$FINALIZE_RECORD" > "$FINALIZE_RECORD.tmp" \
    && mv "$FINALIZE_RECORD.tmp" "$FINALIZE_RECORD" || { echo "[FAIL] finalize.json 기록 실패: $FINALIZE_RECORD" >&2; return 1; }
}

# archive: 원본 반영·worktree 삭제보다 먼저. 실패하면 finalize 중단(원본·worktree 불변). 결과: FINALIZE_ARCHIVE_DIR FINALIZE_RECORD
feature_finalize_archive() {
  local id src="$FEATURE_SOURCE_ROOT" dir stamp conflicts_json runtime
  runtime="$(binding_object "$FEATURE_ROOT")" || return 1   # worktree 를 지운 뒤에도 이 피처의 버전을 찾는다
  id="$(jq -r .feature "$FEATURE_META")"
  stamp="$(date '+%Y%m%d-%H%M%S')"; dir="$(feature_finalize_archive_dir "$src" "$id")/$stamp"
  [ ! -e "$dir" ] || dir="$dir-$$"
  mkdir -p "$dir" || { echo "[FAIL] archive 디렉터리 생성 실패: $dir" >&2; return 1; }
  conflicts_json="$(printf '%s' "${FINALIZE_CONFLICT_FILES:-}" | jq -R -s 'split("\n") | map(select(length > 0))')"
  jq --arg base "$FINALIZE_BASE_TREE" --arg feat "$FINALIZE_FEATURE_TREE" --arg src_tree "$FINALIZE_SOURCE_TREE" --arg merge "${FINALIZE_MERGE_TREE:-}" \
     --argjson conflicts "$conflicts_json" --arg now "$(date '+%FT%T%z')" \
     --arg approval "$(feature_finalize_approval_kind)" --argjson runtime "$runtime" \
     '. + {archived_at:$now, approval:$approval, base_tree:$base, feature_tree:$feat, source_before_tree:$src_tree, merge_tree:(if $merge=="" then null else $merge end), conflict_files:$conflicts}
      + (if $runtime == null then {} else {runtime:$runtime} end)' \
     "$FEATURE_META" > "$dir/manifest.json" || { echo "[FAIL] manifest.json 기록 실패" >&2; return 1; }
  # 피처 delta B→F. binary 포함, rename 감지 없음(적용·복구가 경로 단위로 단순하도록)
  git -C "$src" diff-tree -r -p --binary --no-renames "$FINALIZE_BASE_TREE" "$FINALIZE_FEATURE_TREE" > "$dir/feature.patch" \
    || { echo "[FAIL] feature.patch 기록 실패" >&2; return 1; }
  cp -R "$FEATURE_ROOT/$WORK_DIR" "$dir/agent-work" || { echo "[FAIL] worktree .agent-work 보존 실패" >&2; return 1; }
  product_acceptance_archive_check "$dir" "${FINALIZE_PRODUCT_ACCEPTANCE:-null}" || return 1
  FINALIZE_ARCHIVE_DIR="$dir"; FINALIZE_RECORD="$dir/finalize.json"
  jq -n --argjson version "$FEATURE_FINALIZE_VERSION" --arg feature "$id" --arg branch "$FEATURE_BRANCH" --arg worktree "$FEATURE_ROOT" \
     --arg source_root "$src" --arg main_root "$FEATURE_MAIN_ROOT" --arg head "$(git -C "$src" rev-parse HEAD 2>/dev/null || true)" \
     --arg created "$(jq -r '.created_at // empty' "$FEATURE_META")" \
     --arg base "$FINALIZE_BASE_TREE" --arg feat "$FINALIZE_FEATURE_TREE" --arg src_tree "$FINALIZE_SOURCE_TREE" --arg merge "${FINALIZE_MERGE_TREE:-}" \
     --argjson conflicts "$conflicts_json" --arg now "$(date '+%FT%T%z')" --arg approval "$(feature_finalize_approval_kind)" \
     --argjson product_acceptance "${FINALIZE_PRODUCT_ACCEPTANCE:-null}" --argjson acceptance "$(feature_finalize_acceptance_json)" --argjson merge_verification "${FINALIZE_MERGE_VERIFY:-null}" --argjson runtime "$runtime" \
     '{version:$version, feature:$feature, branch:$branch, worktree:$worktree, source_root:$source_root, main_root:$main_root, head:$head,
       approval:$approval, acceptance:$acceptance, product_acceptance:$product_acceptance, merge_verification:$merge_verification,
       bootstrap_created_at:$created, base_tree:$base, feature_tree:$feat, source_before_tree:$src_tree,
       merge_tree:(if $merge=="" then null else $merge end), source_after_tree:null, conflict_files:$conflicts,
       status:"PENDING", cleanup:{worktree_removed:false, branch_deleted:false, error:null}, finalized_at:null, updated_at:$now}
      + (if $runtime == null then {} else {runtime:$runtime} end)' \
     > "$FINALIZE_RECORD.tmp" && mv "$FINALIZE_RECORD.tmp" "$FINALIZE_RECORD" || { echo "[FAIL] finalize.json 생성 실패" >&2; return 1; }
  echo "[finalize] archive: $dir (manifest.json, feature.patch, finalize.json, agent-work/)"
}

# 반영 근거: APPROVED(리뷰 APPROVE + verify — DONE) / USER_ACCEPTED_UNAPPROVED(리뷰 미승인, 사용자 수용 + 모델 없는 최종 검사). 같은 엔진, 다른 사실.
feature_finalize_approval_kind() { [ "${FINALIZE_MODE:-approved}" = unapproved ] && echo USER_ACCEPTED_UNAPPROVED || echo APPROVED; }
feature_finalize_acceptance_json() { # 미승인 모드: 수용 기록의 결속 정보 + 병합 결과 검증 여부 / 정상 모드: null
  [ "${FINALIZE_MODE:-approved}" = unapproved ] || { echo null; return 0; }
  jq -c --arg merge "${FINALIZE_MERGE_TREE:-}" --arg feat "$FINALIZE_FEATURE_TREE" --arg accepted "${FINALIZE_ACCEPT_MERGE:-}" \
    '{escalation_id, resolution_sha256, review_sha256, review_status, user_acceptance, verification, unresolved_issue_ids:[.unresolved_issues[].id], tree,
      merge_verification:(if $merge == $feat then "SAME_AS_VERIFIED_TREE" elif $accepted != "" and $accepted == $merge then "NOT_RUN_USER_ACCEPTED_MERGE" else "NOT_RUN" end),
      conflict_resolutions:$resolutions}' --argjson resolutions "${FINALIZE_CONFLICT_RESOLUTIONS:-[]}" \
    "$FEATURE_ROOT/$WORK_DIR/user-acceptance.json"
}

# 기존 반영(정상 finalize·미승인 반영·러너 밖 수동 반영 archive)과 지금 원본의 읽기 전용 대조(goal 71 R57).
# 원본 working tree·실제 index·worktree·archive 를 쓰지 않고 delta 를 다시 적용하지 않는다(지금 원본 tree 를 계산하려고 git object 만 만든다).
# 피처 delta(B→F)의 경로마다 지금 원본이 F 내용(있음)·B 내용(없음)·그 밖(달라짐)인지, 그리고 반영 결과(merge tree) 이후 피처 delta 밖에서 바뀐 경로를 나눈다.
# 판정: APPLIED_INTACT(원본 = 기록된 반영 결과) / FEATURE_DELTA_PRESENT(피처 delta 는 모두 있고 그 밖이 바뀜) / NOT_APPLIED(하나도 없음) / UNDETERMINED(섞임 — 사람이 확인)
feature_finalize_diagnose() { # id [archive-dir] [source-root]
  local id="$1" dir="${2:-}" src="${3:-}" man base feat merge cur p fb bb cb delta present="" absent="" diverged="" later="" verdict t
  [ -n "$src" ] || src="$(git rev-parse --show-toplevel)" || return 1
  if [ -z "$dir" ]; then
    dir="$(ls -1d "$(feature_finalize_archive_dir "$src" "$id")"/*/ 2>/dev/null | sed 's|/$||' | sort | tail -1)" || dir=""
  fi
  [ -n "$dir" ] && [ -d "$dir" ] || { echo "[FAIL] feature $id 의 archive 가 없다: $(feature_finalize_archive_dir "$src" "$id")" >&2; return 1; }
  man="$dir/finalize.json"; [ -f "$man" ] || man="$dir/manifest.json"
  [ -f "$man" ] || { echo "[FAIL] archive 에 finalize.json·manifest.json 이 없다: $dir" >&2; return 1; }
  base="$(jq -r '.base_tree // .bootstrap_tree // empty' "$man")"; feat="$(jq -r '.feature_tree // empty' "$man")"; merge="$(jq -r '.merge_tree // empty' "$man")"
  for t in "$base" "$feat"; do
    [ -n "$t" ] && git -C "$src" cat-file -e "$t^{tree}" 2>/dev/null || { echo "[FAIL] archive 기록($man)의 B/F tree 를 읽을 수 없다(${t:-없음}) — 대조할 수 없다" >&2; return 1; }
  done
  [ -z "$merge" ] || git -C "$src" cat-file -e "$merge^{tree}" 2>/dev/null || merge=""
  cur="$(cd "$src" && snapshot_worktree_tree)" || { echo "[FAIL] 원본 snapshot 실패" >&2; return 1; }
  delta="$(git -C "$src" diff-tree -r -z --name-only --no-renames "$base" "$feat" | tr '\0' '\n')"
  while IFS= read -r p; do
    [ -n "$p" ] || continue
    fb="$(git --literal-pathspecs -C "$src" ls-tree "$feat" -- "$p" | awk '{print $1, $3}')"; bb="$(git --literal-pathspecs -C "$src" ls-tree "$base" -- "$p" | awk '{print $1, $3}')"
    cb="$(git --literal-pathspecs -C "$src" ls-tree "$cur" -- "$p" | awk '{print $1, $3}')"
    if [ "$cb" = "$fb" ]; then present="$present$p"$'\n'
    elif [ "$cb" = "$bb" ]; then absent="$absent$p"$'\n'
    else diverged="$diverged$p"$'\n'; fi
  done <<< "$delta"
  if [ -n "$merge" ]; then
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      printf '%s\n' "$delta" | grep -qxF -- "$p" || later="$later$p"$'\n'
    done < <(git -C "$src" diff-tree -r -z --name-only --no-renames "$merge" "$cur" | tr '\0' '\n')
  fi
  if [ -n "$merge" ] && [ "$cur" = "$merge" ]; then verdict=APPLIED_INTACT
  elif [ -z "$absent$diverged" ] && [ -n "$present" ]; then verdict=FEATURE_DELTA_PRESENT
  elif [ -z "$present$diverged" ]; then verdict=NOT_APPLIED
  else verdict=UNDETERMINED; fi
  echo "[finalize-diagnose] feature $id — 읽기 전용 대조(아무것도 쓰지 않고 다시 적용하지 않는다). archive $dir ($(basename "$man"), status $(jq -r '.status // "기록 없음(수동 archive)"' "$man"))"
  echo "  B ${base:0:12} / F ${feat:0:12} / 기록된 반영 결과 ${merge:0:12} / 지금 원본 ${cur:0:12}"
  echo "  피처 delta(B→F) $(printf '%s' "$present$absent$diverged" | grep -c .)경로: 원본에 있음 $(printf '%s' "$present" | grep -c .) / 없음(B 그대로) $(printf '%s' "$absent" | grep -c .) / 달라짐 $(printf '%s' "$diverged" | grep -c .)"
  [ -z "$absent" ] || printf '%s' "$absent" | sed 's/^/    없음: /'
  [ -z "$diverged" ] || printf '%s' "$diverged" | sed 's/^/    달라짐(F 도 B 도 아님 — 반영 뒤 수정·다른 세션·충돌 해결): /'
  if [ -n "$merge" ]; then
    echo "  반영 결과 이후 피처 delta 밖에서 바뀐 경로 $(printf '%s' "$later" | grep -c .)개(다른 세션·후속 작업 — 피처 소유가 아니다)"
    printf '%s' "$later" | head -20 | sed 's/^/    /'
  else
    echo "  기록에 반영 결과(merge tree)가 없어 피처 delta 밖 변경은 나누지 않았다"
  fi
  case "$verdict" in
    APPLIED_INTACT) echo "  판정 APPLIED_INTACT — 원본이 기록된 반영 결과 그대로다. 다시 적용하지 않는다";;
    FEATURE_DELTA_PRESENT) echo "  판정 FEATURE_DELTA_PRESENT — 피처 delta 는 모두 원본에 있고 그 뒤 다른 경로가 바뀌었다. 다시 적용하지 않는다. 지금 원본의 검사 결과는 이 archive 의 검사 기록으로 대신하지 않는다";;
    NOT_APPLIED) echo "  판정 NOT_APPLIED — 피처 delta 가 원본에 없다. 반영하려면 정식 경로(--finalize·--apply-unapproved)로"; ;;
    *) echo "  판정 UNDETERMINED — 피처 delta 일부만 있거나 달라진 경로가 있다. 자동으로 반영·원복하지 않는다. 위 경로를 사람이 확인";;
  esac
  FINALIZE_DIAGNOSE_VERDICT="$verdict"
}
