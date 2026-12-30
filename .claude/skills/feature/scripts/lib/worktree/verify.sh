#!/usr/bin/env bash
# 병합 결과를 격리된 작업 트리에서 검증한다.

# 병합 결과 M(FINALIZE_MERGE_TREE)의 격리 검사 — 정상 verify 와 같은 명령·한도(RISK_VERIFY_CMD → TEST_CMD+LINT_CMD, VERIFY_TIMEOUT_SEC), 모델 0회.
# 사본은 원본 저장소의 임시 detached worktree(TMPDIR)다 — 원본 working tree·실제 index·피처 worktree 의 추적 파일은 쓰지 않는다.
# 의존성: F 를 검사한 환경인 피처 worktree 의 gitignore 대상(최상위 항목) 중 M 에서도 ignored 인 것만 symlink 로 건다(복사하지 않는다 — 비밀 파일 사본을 만들지 않는다).
#   스킬 런타임의 빌드 산출물(runtime_artifact_build_output)은 걸지 않는다 — 검사가 그것을 바꾸면 피처 worktree 의 원본이 바뀐다.
#   상위 디렉터리째 ignored 여도(`.claude/` 등) 산출물이 같이 걸리지 않게 그 경로만 항목별로 나눠 건다.
# 결과: FINALIZE_MERGE_VERIFY(JSON) / 반환 0 PASS · 20 FAIL · 30 검사 불가(INCONCLUSIVE·TIMEOUT·위험도 판정 불가·검사가 사본을 바꿈) · 1 사본 준비 실패
feature_finalize_verify_merge() {
  local src="$FEATURE_SOURCE_ROOT" tmp vwt log limit rv_rc=0 risk=SKIPPED status before after entry links=() queue=() qi=0 child deps="" unlinked="" diff_paths extra rc
  tmp="$(mktemp -d "${TMPDIR:-/tmp}/feature-merge-verify.XXXXXX")" || return 1
  tmp="$(cd "$tmp" && pwd -P)"; vwt="$tmp/m"
  mkdir -p "$src/$WORK_DIR/merge-verify" || { rm -rf "$tmp"; return 1; }
  log="$src/$WORK_DIR/merge-verify/$(date '+%Y%m%d-%H%M%S')-${FINALIZE_MERGE_TREE:0:12}.log"; [ ! -e "$log" ] || log="${log%.log}-$$.log"
  if ! git -C "$src" worktree add -q --detach --no-checkout "$vwt" HEAD >/dev/null 2>&1 || ! feature_worktree_materialize "$vwt" "$FINALIZE_MERGE_TREE" >/dev/null; then
    echo "[FAIL] 병합 결과 검사용 임시 worktree 준비 실패($vwt)" >&2
    git -C "$src" worktree remove --force "$vwt" >/dev/null 2>&1; rm -rf "$tmp"; return 1
  fi
  while IFS= read -r -d '' entry; do queue+=("$entry"); done < <(git -C "$FEATURE_ROOT" ls-files -z --others --ignored --exclude-standard --directory 2>/dev/null)
  while [ "$qi" -lt "${#queue[@]}" ]; do
    entry="${queue[$qi]}"; qi=$((qi + 1))
    case "${entry%/}" in ''|"$WORK_DIR"|"$WORK_DIR"/*|.git|.git/*) continue;; esac
    [ ! -e "$vwt/${entry%/}" ] && [ ! -L "$vwt/${entry%/}" ] || continue
    git -C "$vwt" check-ignore -q -- "$entry" || continue
    entry="${entry%/}"
    if runtime_artifact_build_output "$FEATURE_ROOT" "$entry"; then unlinked="$unlinked$entry"$'\n'; continue; fi
    if runtime_artifact_build_output_parent "$FEATURE_ROOT" "$entry"; then
      mkdir -p "$vwt/$entry"
      for child in "$FEATURE_ROOT/$entry"/* "$FEATURE_ROOT/$entry"/.[!.]* "$FEATURE_ROOT/$entry"/..?*; do
        [ -e "$child" ] || [ -L "$child" ] || continue
        child="$entry/${child##*/}"; [ ! -d "$FEATURE_ROOT/$child" ] || child="$child/"
        queue+=("$child")
      done
      continue
    fi
    mkdir -p "$(dirname "$vwt/$entry")" && ln -s "$FEATURE_ROOT/$entry" "$vwt/$entry" && links+=("$vwt/$entry") && deps="$deps$entry"$'\n'
  done
  before="$(cd "$vwt" && snapshot_worktree_tree)" || before=""
  limit="${VERIFY_TIMEOUT_SEC:-3600}"
  TEST_OUTCOME=NOT_RUN; TEST_OUTCOME_CAUSE=""; BOUNDED_EXIT_CODE=""; risk=NOT_RUN
  if [ -n "$before" ]; then
    if ! diff_paths="$(git -C "$src" diff-tree -r -z --name-only --no-renames "$FINALIZE_MERGE_TREE" "$before" | tr '\0' '\n')"; then
      echo "[finalize] 병합 결과 검사 사본과 M($FINALIZE_MERGE_TREE) 비교 실패 — 검사하지 않는다" >&2
      before=""; TEST_OUTCOME_CAUSE=check_tree_compare_failed
    elif [ -n "$diff_paths" ]; then
      extra="$(grep -cvxF -f <(printf '%s' "$deps") <<<"$diff_paths")" || [ "$?" = 1 ] || extra=error
      if [ "$extra" != 0 ]; then
        echo "[finalize] 병합 결과 검사 사본이 M($FINALIZE_MERGE_TREE)과 다르다(연결한 ignored 입력 밖의 차이 $extra) — 검사하지 않는다" >&2
        before=""; TEST_OUTCOME_CAUSE=check_tree_mismatch
      fi
    fi
  fi
  if [ -n "$before" ]; then
    rv_rc=0; (cd "$vwt" && risk_verify_run "finalize merge-verify ${FINALIZE_MERGE_TREE:0:12}") || rv_rc=$?
    case "$rv_rc" in 0) risk=PASS;; 10) risk=SKIPPED;; 20) risk=VIOLATION;; 30) risk=ERROR;; 40) risk=NEEDS_USER;; *) risk=HELPER_FAILED;; esac
  fi
  if [ "$risk" = PASS ] || [ "$risk" = SKIPPED ]; then
    echo "[finalize] 병합 결과 검사: $TEST_CMD → $LINT_CMD (사본 $vwt, 한도 ${limit}s, 로그 $log)"
    bounded_group_run finalize-merge-verify "$limit" 10 "${log%.log}.timeout" "$log" "$vwt" \
      bash -c 'trap : TERM; bash -c "$1" && { echo "[$(date "+%F %T")] [finalize] 린트: $2"; bash -c "$2"; }' verify "$TEST_CMD" "$LINT_CMD"
    test_outcome_classify
  fi
  after="$(cd "$vwt" && snapshot_worktree_tree)" || after=""
  case "$risk:$TEST_OUTCOME" in
    *:PASS) status=PASS;;
    VIOLATION:*|*:FAIL) status=FAIL;;
    *) status=INCONCLUSIVE;;
  esac
  if [ "$status" = PASS ] && { [ -z "$before" ] || [ "$before" != "$after" ]; }; then status=INCONCLUSIVE; TEST_OUTCOME_CAUSE="${TEST_OUTCOME_CAUSE:-check_modified_tree}"; fi
  [ "${#links[@]}" = 0 ] || rm -f "${links[@]}"
  git -C "$src" worktree remove --force "$vwt" >/dev/null 2>&1 || echo "[WARN] 병합 결과 검사용 임시 worktree 제거 실패: $vwt — git worktree prune 으로 정리" >&2
  rm -rf "$tmp"
  FINALIZE_MERGE_VERIFY="$(jq -nc --arg status "$status" --arg merge "$FINALIZE_MERGE_TREE" --arg base "$FINALIZE_BASE_TREE" --arg source "$FINALIZE_SOURCE_TREE" \
    --arg feature "$FINALIZE_FEATURE_TREE" --arg risk "$risk" --arg outcome "$TEST_OUTCOME" --arg cause "$TEST_OUTCOME_CAUSE" --arg exit "${BOUNDED_EXIT_CODE:-}" \
    --arg log "$log" --arg test_cmd "$TEST_CMD" --arg lint_cmd "$LINT_CMD" --arg risk_cmd "${RISK_VERIFY_CMD:-}" --argjson limit "$limit" \
    --argjson deps "$(printf '%s' "$deps" | jq -R -s 'split("\n") | map(select(length > 0))')" \
    --argjson unlinked "$(printf '%s' "$unlinked" | jq -R -s 'split("\n") | map(select(length > 0))')" --arg now "$(date '+%FT%T%z')" \
    '{status:$status, merge_tree:$merge, base_tree:$base, source_tree:$source, feature_tree:$feature,
      risk_verify:$risk, test_lint:{status:$outcome, cause:(if $cause == "" then null else $cause end), exit_code:(if $exit == "" then null else ($exit|tonumber) end)},
      commands:{risk_verify:$risk_cmd, test:$test_cmd, lint:$lint_cmd}, timeout_sec:$limit, log:$log,
      environment:{copy:"temporary detached worktree of M (tracked + untracked snapshot)", ignored_inputs_symlinked_from_feature_worktree:$deps, build_outputs_not_linked:$unlinked}, verified_at:$now}')"
  echo "[finalize] 병합 결과 검사 $status — 위험도 검증 $risk, TEST+LINT $TEST_OUTCOME${TEST_OUTCOME_CAUSE:+($TEST_OUTCOME_CAUSE)}, 로그 $log"
  case "$status" in PASS) rc=0;; FAIL) rc=20;; *) rc=30;; esac
  return "$rc"
}
