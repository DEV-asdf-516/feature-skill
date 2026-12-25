#!/usr/bin/env bash
# Authority-input identity, completed-unit evidence and ignored-file preservation.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

# Identity of the authority inputs that cannot change underneath a recovery. The
# worker's output and implementation context are deliberately not part of this
# identity: they change as each approved unit is completed.
chain_recovery_contract_binding() {
  local path digest
  (set -o pipefail; {
    # Path-independent policy strings are pinned with the actual inputs but
    # never copied to the plan as raw commands.
    printf '%s\0' "${UNIT_CHECK_CMD:-}" "${TARGETED_TEST_UNSET_ENV:-}" "${TARGETED_TEST_TIMEOUT_SEC:-}" \
      "${UNIT_CHECK_POLICY_PATHS:-}" "${TEST_CMD:-}" "${LINT_CMD:-}"
    for path in "$CONTRACT_FILE" "$CONTRACT_STATE" "$DECISIONS_JOURNAL" "$CONTRACT_REQUEST_TXT" \
                "$UNITS_MANIFEST_LOCK" "$FEATURE_SCOPE_LOCK"; do
      [ ! -L "$path" ] || return 1
      if [ -f "$path" ]; then
        digest="$(sha256_stdin < "$path")" || return 1
        printf '%s\0' "$digest"
      elif [ ! -e "$path" ]; then
        printf 'missing\0'
      else
        return 1
      fi
    done
  } | sha256_stdin)
}

chain_recovery_done_evidence() { # unit ID
  local dir="$WORK_DIR/units/$1" path digest
  [ -f "$dir/done.json" ] && [ ! -L "$dir" ] || return 1
  (set -o pipefail; {
    for path in done.json done-tree.json before.tree worker-result.json context-updates.json worker-rerun-owed.json scope.json; do
      if [ "$path" = worker-rerun-owed.json ] && [ "${2:-}" = before-text-check ]; then
        printf 'missing\0'; continue
      fi
      [ ! -L "$dir/$path" ] || return 1
      if [ -f "$dir/$path" ]; then
        digest="$(sha256_stdin < "$dir/$path")" || return 1
        printf '%s\0' "$digest"
      elif [ ! -e "$dir/$path" ]; then
        printf 'missing\0'
      else
        return 1
      fi
    done
  } | sha256_stdin)
}

# Discover directly declared paths and literal file tokens in named test
# scripts. This is a bounded read, not execution or dependency inference.
chain_recovery_ignored_paths() {
  local manifest="$UNITS_MANIFEST_LOCK" candidates p size rc root work
  candidates="$(jq -r --arg unit "${1:-}" '
    .units[] | select($unit=="" or .id==$unit) | (.targeted_test.argv // [])[], (.scope.files // [])[]' "$manifest")" || return 1
  root="$(pwd -P)" && work="$(cd "$WORK_DIR" && pwd -P)" || return 1
  case "$work" in "$root"/*) work="${work#"$root"/}";; *) work='';; esac
  (set -o pipefail
    {
      printf '%s\n' "$candidates"
      printf '%s\n' "${UNIT_CHECK_POLICY_PATHS:-}" | tr ' ' '\n'
      while IFS= read -r p; do
        p="${p#./}"
        [[ "${p##*/}" == *.* ]] || continue
        case "${p##*.}" in sh|bash|py|js|mjs|cjs|ts) ;; *) continue;; esac
        [ -f "$p" ] && [ ! -L "$p" ] && [ "$(reference_path_inside "$p")" = "$p" ] || continue
        size="$(wc -c < "$p")" || exit 1
        [ "$size" -le 65536 ] || continue
        # Only recognize literal operands at known read sites. In particular
        # do not infer inputs from argv of printf/tee or from destinations of
        # shell output redirections. The script is never evaluated.
        jq -Rr '
          def literals: scan("\"[^\"]*\"|\u0027[^\u0027]*\u0027|[\\p{L}\\p{N}_./-]+")
            | if startswith("\"") or startswith("\u0027") then .[1:-1] else . end
            | select(explode | all(.[]; . >= 32 and . != 127 and . != 36 and . != 96));
          def quoted: "\"[^\"]*\"|\u0027[^\u0027]*\u0027";
          def input: "[0-9]*<(?![<&])[ \\t]*(?:" + quoted + "|[^ \\t<>|;&\u0027\"]+)";
          def output: "(?:[0-9]*>&[0-9-]+|(?:[0-9]*>>?\\|?|&>>?)[ \\t]*(?:" + quoted + "|[^ \\t<>|;&\u0027\"]+))";
          def commands: scan("(?:" + quoted + "|" + output + "|[^\u0027\"|;&])+");
          def sites: scan("(?:" + quoted + "|" + output + "|" + input + "|[^\u0027\"<>|;& \\t]+)");
          commands
          | sub("^\\s*(?:(?:if|elif|then|!|exec)[ \\t]+)*"; "") as $line
          | ($line | sub("^(?:[A-Za-z_][A-Za-z0-9_]*=(?:" + quoted + "|[^ \\t]+)?[ \\t]+)*"; "")
             | select(test("^(grep|egrep|fgrep|cat|cmp|diff|cut|head|tail|wc|sort|uniq|sha256sum|shasum|jq|test|\\[)[ \\t]"))
             | sites | select(test("^" + output + "$") | not) | literals),
            ($line | sites | select(test("^" + input + "$")) | sub("^[0-9]*<[ \\t]*"; "") | literals)' < "$p" || exit 1
      done <<< "$candidates"
    } | LC_ALL=C sort -u | while IFS= read -r p; do
      p="${p#./}"
      case "$p" in ''|/*|-*|..|../*|*/../*|*/..) continue;; esac
      [ -z "$work" ] || case "$p" in "$work"|"$work"/*) continue;; esac
      [[ "$p" != *[[:cntrl:]]* ]] || exit 1
      rc=0; git check-ignore -q -- "$p" 2>/dev/null || rc=$?
      [ "$rc" -ne 1 ] || continue
      [ "$rc" -eq 0 ] || exit 1
      if [ ! -e "$p" ] && [ ! -L "$p" ]; then
        # Record absence too: creation of a relevant ignored file is drift.
        case "$p" in */) continue;; esac
        printf '%s\n' "$p"
        continue
      fi
      # Plain files are copied exactly. Refuse ignored directories or aliases
      # at an actually named existing input, not unknown sibling caches.
      if [ -d "$p" ] && [ ! -L "$p" ]; then
        if grep -Fxq -- "$p" <<< "$candidates" || grep -Fxq -- "./$p" <<< "$candidates"; then
          printf '복구 보존 대상인 ignored 디렉터리는 명시 파일로 좁혀야 합니다: %s\n' "$p" >&2
          exit 1
        fi
        continue
      fi
      if ! [ -f "$p" ] || [ -L "$p" ] || ! [ "$(reference_path_inside "$p")" = "$p" ]; then
        printf '복구 보존 대상인 ignored 입력을 안전하게 고정할 수 없습니다: %s\n' "$p" >&2
        exit 1
      fi
      printf '%s\n' "$p"
    done | LC_ALL=C sort -u
  )
}

chain_recovery_ignored_manifest() { # newline-delimited validated file list
  local p mode sha
  (set -o pipefail
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      case "$p" in ''|/*|-*|..|../*|*/../*|*/..) exit 1;; esac
      [[ "$p" != *[[:cntrl:]]* ]] || exit 1
      if [ ! -e "$p" ] && [ ! -L "$p" ]; then
        jq -nc --arg p "$p" '{path:$p,absent:true}' || exit 1
        continue
      fi
      [ -f "$p" ] && [ ! -L "$p" ] && [ "$(reference_path_inside "$p")" = "$p" ] || exit 1
      mode="$(stat -c %a -- "$p" 2>/dev/null || stat -f %Lp -- "$p" 2>/dev/null)" || exit 1
      sha="$(sha256_stdin < "$p")" || exit 1
      jq -nc --arg p "$p" --arg m "$mode" --arg sha "$sha" '{path:$p,mode:$m,sha256:$sha}' || exit 1
    done <<< "$1" | jq -csS '.'
  )
}

# Re-scan the current scripts, not just the plan allowlist. An authorized
# worker can add a new literal dependency without changing the contract argv.
chain_recovery_live_ignored_manifest() {
  local paths
  paths="$(chain_recovery_ignored_paths "${1:-}")" || return 1
  chain_recovery_ignored_manifest "$paths"
}

chain_recovery_live_ignored_sha() {
  local manifest
  manifest="$(chain_recovery_live_ignored_manifest "${1:-}")" || return 1
  printf '%s' "$manifest" | sha256_stdin
}

chain_recovery_check_ignored_copy() { # preservation directory, canonical plan
  local expected actual
  expected="$(jq -ceS '.ignored_inputs // []' <<< "$2")" || return 1
  [ "$expected" != '[]' ] || return 0
  [ -d "$1/ignored-inputs" ] && [ ! -L "$1/ignored-inputs" ] || return 1
  actual="$(cd "$1/ignored-inputs" && chain_recovery_ignored_manifest "$(jq -r '.[].path' <<< "$expected")")" || return 1
  [ "$expected" = "$actual" ]
}
