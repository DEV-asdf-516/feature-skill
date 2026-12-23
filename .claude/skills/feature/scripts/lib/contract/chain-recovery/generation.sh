#!/usr/bin/env bash
# Sealed Git packs, activation, supersession journal and authority-input guards.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

# Write the recovery checkpoint only after independently proving that the pack
# can be indexed and that the tree and staged entries are readable from it.
# There is no automatic restore of the user's worktree or index.
# Scope object validation to the sealed bare repository, never the user index.
chain_recovery_bare_git() { # bare repository, git argv...
  local bare="$1"
  shift
  env -u GIT_DIR -u GIT_WORK_TREE -u GIT_INDEX_FILE git --git-dir="$bare" "$@"
}

chain_recovery_save_pack() { # destination directory, exact planned tree
  local dest="$1" tree="$2" index oid modes fmt
  index="$(git rev-parse --path-format=absolute --git-path index)" || return 1
  [ -f "$index" ] && [ ! -L "$index" ] || return 1
  [ -z "$(git rev-parse --shared-index-path)" ] || return 1
  fmt="$(git rev-parse --show-object-format)" || return 1
  cp -p "$index" "$dest/index" || return 1
  (
    set -e -o pipefail
    git init --quiet --bare --object-format="$fmt" "$dest/repo" || exit 1
    export GIT_OPTIONAL_LOCKS=0
    # Index object roots can include staged blobs different from the visible
    # working files. Gitlinks name commits held in the submodule, not this pack.
    {
      printf '%s\n' "$tree"
      GIT_INDEX_FILE="$dest/index" git ls-files --stage -z |
        while IFS= read -r -d '' modes; do
          modes="${modes%%$'\t'*}"
          [ "${modes%% *}" != 160000 ] || continue
          oid="${modes#* }"
          printf '%s\n' "${oid%% *}"
        done
    } > "$dest/object-roots" || exit 1
    git pack-objects --revs --stdout < "$dest/object-roots" | chain_recovery_bare_git "$dest/repo" index-pack --stdin --strict >/dev/null || exit 1
    while IFS= read -r oid; do chain_recovery_bare_git "$dest/repo" cat-file -e "$oid" || exit 1; done < "$dest/object-roots"
    chain_recovery_bare_git "$dest/repo" cat-file -e "$tree^{tree}" || exit 1
    chain_recovery_bare_git "$dest/repo" fsck --no-reflogs --no-dangling --no-progress --full --no-cache "$tree" >/dev/null 2>&1
  )
}

# This writes only recovery artifacts. The caller must already hold the runner
# lock, validate the explicit approval, and reject conflicting native requests.
# Sealing the manifest is the first durable effect; a half-written backup has
# no resume authority. Retrying a seal must never recopy over historical data.
chain_recovery_seal() { # exact approved canonical plan, 64-digit approval ID, [kind when it succeeds the active generation]
  local approved="$1" id="$2" kind="${3:-}" base="$WORK_DIR/recovery" fresh sealed existing
  [[ "$id" =~ ^[0-9a-f]{64}$ ]] || return 1
  [ "$id" = "$(printf '%s\n' "$approved" | sha256_stdin)" ] || return 1
  [ ! -L "$base" ] && [ ! -L "$base/approved" ] || return 1
  if [ -n "$kind" ]; then [ "$(chain_recovery_active_id)" = "$CHAIN_RECOVERY_ID" ] || return 1
  else [ ! -e "$base/active.json" ] && [ ! -L "$base/active.json" ] || return 1; fi
  sealed="$base/approved/$id"
  # An archived/consumed approval cannot create a second recovery.
  [ ! -e "$sealed" ] && [ ! -L "$sealed" ] || return 2
  existing="$(chain_recovery_build_plan "$kind")" && [ "$existing" = "$approved" ] || return 1
  (
    set -e -o pipefail
    umask 077
    mkdir -p "$base/approved" || exit 1
    fresh="$(mktemp -d "$base/preparing.XXXXXX")" || exit 1
    printf '%s\n' "$approved" > "$fresh/plan.json" || exit 1
    local p
    mkdir -p "$fresh/ignored-inputs" || exit 1
    while IFS= read -r p; do
      [ -n "$p" ] || continue
      [ -f "$p" ] && [ ! -L "$p" ] && [ "$(reference_path_inside "$p")" = "$p" ] || exit 1
      mkdir -p "$fresh/ignored-inputs/$(dirname -- "$p")" || exit 1
      cp -p -- "$p" "$fresh/ignored-inputs/$p" || exit 1
    done < <(jq -r '.ignored_inputs[] | select(.absent != true) | .path' <<< "$approved")
    chain_recovery_check_ignored_copy "$fresh" "$approved" || exit 1
    chain_recovery_save_pack "$fresh" "$(jq -r .tree <<< "$approved")" || exit 1
    # Preserve old result/closure and attempt history; do not copy the real
    # .git directory, model output outside this work area, or other features.
    tar -cf "$fresh/unit-evidence.tar" -C "$WORK_DIR" units || exit 1
    tar -tf "$fresh/unit-evidence.tar" >/dev/null || exit 1
    [ "$(chain_recovery_build_plan "$kind")" = "$approved" ] || exit 1
    jq -nc --arg id "$id" --arg p "$(sha256_stdin < "$fresh/plan.json")" \
      --arg u "$(sha256_stdin < "$fresh/unit-evidence.tar")" \
      --arg i "$(sha256_stdin < "$fresh/index")" --arg r "$(sha256_stdin < "$fresh/object-roots")" \
      '{version:1, approval_id:$id, plan_sha256:$p, prior_evidence_sha256:$u, index_sha256:$i, object_roots_sha256:$r}' > "$fresh/seal.json" || exit 1
    mv "$fresh" "$sealed"
  )
}

# Recheck the sealed bytes and the restoration objects on entry (not on the
# ordinary unit path). A receipt cannot authorize writes without intact evidence.
chain_recovery_check_pack() { # approved directory, exact canonical plan
  local dir="$1" plan="$2" name expected roots tree oid
  [ -d "$dir/repo" ] && [ ! -L "$dir/repo" ] || return 1
  for name in index unit-evidence.tar object-roots; do
    [ -f "$dir/$name" ] && [ ! -L "$dir/$name" ] || return 1
  done
  expected="$(jq -er .index_sha256 "$dir/seal.json")" &&
    [ "$expected" = "$(sha256_stdin < "$dir/index")" ] || return 1
  expected="$(jq -er .prior_evidence_sha256 "$dir/seal.json")" &&
    [ "$expected" = "$(sha256_stdin < "$dir/unit-evidence.tar")" ] || return 1
  roots="$(jq -er .object_roots_sha256 "$dir/seal.json")" &&
    [ "$roots" = "$(sha256_stdin < "$dir/object-roots")" ] || return 1
  tree="$(jq -er '.tree | select(test("^[0-9a-f]{40,64}$"))' <<< "$plan")" || return 1
  (
    while IFS= read -r oid; do
      [[ "$oid" =~ ^[0-9a-f]{40,64}$ ]] && chain_recovery_bare_git "$dir/repo" cat-file -e "$oid" || exit 1
    done < "$dir/object-roots"
    chain_recovery_bare_git "$dir/repo" fsck --no-reflogs --no-dangling --no-progress --full --no-cache "$tree" >/dev/null 2>&1
  )
}

# The active pointer is separate from the old ledger and unit records. It is
# meaningful only with the original approval and the exact sealed plan.
chain_recovery_active_id() {
  local active="$WORK_DIR/recovery/active.json"
  [ ! -L "$WORK_DIR/recovery" ] && [ ! -L "$active" ] && [ -f "$active" ] || return 1
  jq -esr 'select(length == 1) | .[0] | select(keys == ["approval_id","version"] and .version == 1) | .approval_id | select(type == "string" and test("^[0-9a-f]{64}$"))' "$active"
}

# Read the immutable approval binding without replaying its Git pack on each
# unit check. Activation still validates the full pack and ignored-input copy.
chain_recovery_bound_plan() { # generation ID; version 1 or successor/release version 2
  local id="$1" dir="$WORK_DIR/recovery/approved/$1" plan
  [[ "$id" =~ ^[0-9a-f]{64}$ ]] && [ ! -L "$WORK_DIR/recovery/approved" ] && [ ! -L "$dir" ] &&
    [ -f "$dir/plan.json" ] && [ ! -L "$dir/plan.json" ] || return 1
  plan="$(cat "$dir/plan.json")" && [ "$(printf '%s\n' "$plan" | sha256_stdin)" = "$id" ] || return 1
  jq -e '.version == 1 or (.version == 2 and (.kind == "successor" or .kind == "release"))' <<< "$plan" >/dev/null || return 1
  [ -f "$dir/seal.json" ] && [ ! -L "$dir/seal.json" ] &&
    jq -e --arg id "$id" '.version == 1 and .approval_id == $id and .plan_sha256 == $id' "$dir/seal.json" >/dev/null &&
    [ -f "$dir/approval.receipt" ] && [ ! -L "$dir/approval.receipt" ] &&
    cmp -s "$dir/approval.receipt" <(printf '%s\n' "$id") || return 1
  printf '%s\n' "$plan"
}

chain_recovery_read_active() { # the active plan of version 1 or 2
  local id plan dir
  id="$(chain_recovery_active_id)" && plan="$(chain_recovery_bound_plan "$id")" || return 1
  dir="$WORK_DIR/recovery/approved/$id"
  jq -e '.version == 1 or (.version == 2 and .kind == "successor")' <<< "$plan" >/dev/null &&
    chain_recovery_check_pack "$dir" "$plan" && chain_recovery_check_ignored_copy "$dir" "$plan" || return 1
  printf '%s\n' "$plan"
}

chain_recovery_activate() { # exact plan; separately supplied single-use approval file
  local plan="$1" approval="$2" id base="$WORK_DIR/recovery" dir current
  id="$(printf '%s\n' "$plan" | sha256_stdin)" || return 1
  dir="$base/approved/$id"
  [ -f "$approval" ] && [ ! -L "$approval" ] || return 2
  # No token from a different plan, multi-line approval, or approvals stored
  # under paths supplied by the plan itself.
  [ "$(cat "$approval")" = "$id" ] && [ "$(wc -c < "$approval" | tr -d '[:space:]')" = 65 ] || return 2
  current="$(chain_recovery_plan)" && [ "$current" = "$plan" ] || return 1
  if [ ! -e "$dir" ]; then
    chain_recovery_seal "$plan" "$id" || return 1
  else
    # Sealing can have finished immediately before interruption. Reactivate
    # only the same pending approval, never a cancelled or completed run.
    [ ! -e "$dir/started" ] && [ ! -e "$dir/finished" ] || return 2
    [ ! -L "$dir" ] && [ ! -L "$dir/plan.json" ] && cmp -s "$dir/plan.json" <(printf '%s\n' "$plan") || return 1
    [ ! -L "$dir/seal.json" ] && jq -e --arg id "$id" '.version == 1 and .approval_id == $id and .plan_sha256 == $id' "$dir/seal.json" >/dev/null || return 1
  fi
  [ ! -e "$base/active.json" ] && [ ! -L "$base/active.json" ] || return 2
  chain_recovery_check_pack "$dir" "$plan" || return 1
  (
    set -e -o pipefail
    umask 077
    local tmp
    # Persist the exact proof before publishing an active pointer. A crash in
    # between leaves no authority-bearing pointer and the original token remains.
    if [ ! -e "$dir/approval.receipt" ]; then
      tmp="$(mktemp "$dir/approval.XXXXXX")" || exit 1
      cp "$approval" "$tmp" || exit 1
      cmp -s "$tmp" <(printf '%s\n' "$id") || exit 1
      ln "$tmp" "$dir/approval.receipt" || exit 1
      rm -f "$tmp"
    fi
    [ ! -L "$dir/approval.receipt" ] && cmp -s "$dir/approval.receipt" <(printf '%s\n' "$id") || exit 1
    tmp="$(mktemp "$base/active.XXXXXX")" || exit 1
    jq -nc --arg id "$id" '{version:1, approval_id:$id}' > "$tmp" || exit 1
    # link is exclusive: never replace a different active transaction.
    ln "$tmp" "$base/active.json" || exit 1
    mv "$tmp" "$dir/started" || exit 1
    # Once active exists this exact approval can no longer start again, even
    # if its receipt fails to move. Do not give any other token an effect.
    if [ "$(cat "$approval")" = "$id" ]; then mv "$approval" "$dir/consumed.token"; fi
  )
}

# ---------- Supersession ----------
# recovery/supersede/<successor id>/ holds the approved plan, the approval and the
# journal. Each step can be repeated; the pointer moves by one rename, so exactly one
# generation is active until a release takes the pointer away together with its obligations.
chain_recovery_supersede_open() { # → successor ID of the incomplete journal; 1 none, 2 a journal that cannot be read
  local file id
  for file in "$WORK_DIR"/recovery/supersede/*/journal.json; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    id="${file%/*}"; id="${id##*/}"
    [ -f "$file" ] && [ ! -L "$file" ] && [ ! -L "${file%/*}" ] &&
      jq -es --arg id "$id" 'length == 1 and (.[0] | .version == 1 and .successor == $id and (.steps | type == "array"))' "$file" >/dev/null || return 2
    if ! jq -e '.steps | index("TOKEN_CONSUMED") != null' "$file" >/dev/null; then printf '%s\n' "$id"; return 0; fi
  done
  return 1
}

chain_recovery_supersede_step() { # journal directory, completed step
  local tmp
  [ "${FEATURE_CHAIN_RECOVERY_FAULT:-}" != "supersede-before-$2" ] || exit 97
  tmp="$(mktemp "$1/journal.XXXXXX")" && jq -c --arg s "$2" '.steps |= (if index($s) then . else . + [$s] end)' "$1/journal.json" > "$tmp" && mv "$tmp" "$1/journal.json" || return 1
  [ "${FEATURE_CHAIN_RECOVERY_FAULT:-}" != "supersede-$2" ] || exit 97
}

chain_recovery_supersede() { # successor plan, approval file; 0 applied or resumed, 1 refused, 2 held
  local plan="$1" approval="$2" id kind dir open tmp
  id="$(printf '%s\n' "$plan" | sha256_stdin)" && kind="$(jq -er '.kind' <<< "$plan")" || return 1
  dir="$WORK_DIR/recovery/supersede/$id"
  if open="$(chain_recovery_supersede_open)"; then
    [ "$open" = "$id" ] || return 1
    chain_recovery_supersede_resume "$id"; return
  fi
  [ -f "$approval" ] && [ ! -L "$approval" ] && cmp -s "$approval" <(printf '%s\n' "$id") || return 1
  ! chain_recovery_replan_hold >/dev/null || return 2
  [ ! -e "$WORK_DIR/recovery/approved/$id" ] && [ ! -L "$WORK_DIR/recovery/approved/$id" ] && [ ! -L "$WORK_DIR/recovery/supersede" ] && [ ! -L "$dir" ] &&
    [ ! -e "$dir/journal.json" ] && [ "$(chain_recovery_successor_plan "$kind")" = "$plan" ] || return 1
  mkdir -p "$dir" && chain_recovery_write_once "$dir/plan.json" "$plan" && chain_recovery_write_once "$dir/approval.receipt" "$id" &&
    tmp="$(mktemp "$dir/journal.XXXXXX")" &&
    jq -nc --arg s "$id" --arg p "$CHAIN_RECOVERY_ID" --arg k "$kind" '{version:1, successor:$s, predecessor:$p, kind:$k, steps:[]}' > "$tmp" &&
    jq -c '.steps = ["VERIFIED"]' "$tmp" > "$tmp.new" && mv "$tmp.new" "$tmp" && mv "$tmp" "$dir/journal.json" || return 1
  [ "${FEATURE_CHAIN_RECOVERY_FAULT:-}" != supersede-VERIFIED ] || exit 97
  chain_recovery_supersede_resume "$id"
}

# Until SEALED is recorded the transition still stands on the live state: the predecessor
# must be the verified active generation and the plan must come out the same again. After
# that the journal and the sealed successor are the only inputs, and once the pointer has
# moved the approval, consumed or still waiting, is what completion needs. Writes nothing.
chain_recovery_supersede_ready() { # successor ID; 0 its journal can be completed, with the predecessor loaded while the successor is not sealed yet
  local id="$1" base="$WORK_DIR/recovery" dir plan kind pred sealed f token
  dir="$base/supersede/$id" sealed="$base/approved/$id"
  [ -f "$dir/plan.json" ] && [ ! -L "$dir/plan.json" ] && plan="$(cat "$dir/plan.json")" && [ "$(printf '%s\n' "$plan" | sha256_stdin)" = "$id" ] &&
    [ ! -L "$dir/approval.receipt" ] && cmp -s "$dir/approval.receipt" <(printf '%s\n' "$id") &&
    read -r kind pred < <(jq -r '"\(.kind) \(.predecessor.id)"' <<< "$plan") &&
    jq -e --arg p "$pred" --arg k "$kind" '.predecessor == $p and .kind == $k' "$dir/journal.json" >/dev/null || return 1
  if ! jq -e '.steps | index("SEALED") != null' "$dir/journal.json" >/dev/null; then
    [ "$(chain_recovery_active_id)" = "$pred" ] && CHAIN_RECOVERY_PLAN="$(chain_recovery_read_active)" || return 1
    CHAIN_RECOVERY_ID="$pred"
    [ "$(chain_recovery_build_plan "$kind")" = "$plan" ] || return 1
    if [ ! -e "$sealed" ] && [ ! -L "$sealed" ]; then return 0; fi
    for f in started finished superseded.json; do [ ! -e "$sealed/$f" ] && [ ! -L "$sealed/$f" ] || return 1; done
  fi
  if jq -e '.steps | index("POINTER_SWITCHED") != null' "$dir/journal.json" >/dev/null; then
    token="$sealed/consumed.token"
    [ -e "$token" ] || [ -L "$token" ] || token="$LAUNCH_ROOT/.claude/ALLOW_CHAIN_RECOVERY_REPLAN"
    [ -f "$token" ] && [ ! -L "$token" ] && cmp -s "$token" "$sealed/approval.receipt" || return 1
  fi
  [ ! -L "$sealed" ] && [ ! -L "$sealed/plan.json" ] && cmp -s "$sealed/plan.json" "$dir/plan.json" &&
    [ ! -L "$sealed/seal.json" ] && jq -e --arg id "$id" '.version == 1 and .approval_id == $id and .plan_sha256 == $id' "$sealed/seal.json" >/dev/null &&
    chain_recovery_check_pack "$sealed" "$plan" && chain_recovery_check_ignored_copy "$sealed" "$plan"
}

chain_recovery_supersede_resume() { # successor ID; 0 complete, 1 it cannot be completed
  local id="$1" base="$WORK_DIR/recovery" dir plan kind pred sealed active tmp token="$LAUNCH_ROOT/.claude/ALLOW_CHAIN_RECOVERY_REPLAN"
  dir="$base/supersede/$id" sealed="$base/approved/$id"
  chain_recovery_supersede_ready "$id" && plan="$(cat "$dir/plan.json")" && read -r kind pred < <(jq -r '"\(.kind) \(.predecessor.id)"' <<< "$plan") || return 1
  if [ ! -e "$sealed" ]; then
    chain_recovery_seal "$plan" "$id" "$kind" && chain_recovery_check_pack "$sealed" "$plan" || return 1
  fi
  chain_recovery_write_once "$sealed/approval.receipt" "$id" && chain_recovery_supersede_step "$dir" SEALED || return 1
  chain_recovery_write_once "$base/approved/$pred/superseded.json" "$(jq -nc --arg s "$id" --arg k "$kind" '{version:1, successor:$s, kind:$k}')" &&
    chain_recovery_supersede_step "$dir" PREDECESSOR_MARKED || return 1
  if [ "$kind" = successor ]; then
    active="$(chain_recovery_active_id)" || return 1
    if [ "$active" = "$pred" ]; then
      tmp="$(mktemp "$base/active.XXXXXX")" && jq -nc --arg id "$id" '{version:1, approval_id:$id}' > "$tmp" && mv "$tmp" "$base/active.json" || return 1
    elif [ "$active" != "$id" ]; then return 1; fi
    chain_recovery_write_once "$sealed/started" "$(cat "$base/active.json")" || return 1
  else
    [ ! -L "$base/obligations" ] && mkdir -p "$base/obligations" &&
      chain_recovery_write_once "$base/obligations/$pred.json" "$(jq -c '{version:1, released_from:.predecessor.id, units:.obligations[0].units, carried}' <<< "$plan")" || return 1
    if [ -e "$base/active.json" ] || [ -L "$base/active.json" ]; then
      [ "$(chain_recovery_active_id)" = "$pred" ] && [ ! -e "$base/approved/$pred/released" ] && mv "$base/active.json" "$base/approved/$pred/released" || return 1
    fi
    [ -f "$base/approved/$pred/released" ] && [ ! -L "$base/approved/$pred/released" ] || return 1
  fi
  chain_recovery_supersede_step "$dir" POINTER_SWITCHED || return 1
  # Only the approval of this transition is consumed; any other token stays.
  if [ ! -e "$sealed/consumed.token" ] && [ -f "$token" ] && [ ! -L "$token" ] && cmp -s "$token" "$sealed/approval.receipt"; then
    mv "$token" "$sealed/consumed.token" || return 1
  fi
  [ ! -L "$sealed/consumed.token" ] && cmp -s "$sealed/consumed.token" "$sealed/approval.receipt" || return 1
  chain_recovery_supersede_step "$dir" TOKEN_CONSUMED || return 1
  log "사슬 복구 $pred: 승인된 $kind 계획 $id 로 교체했습니다. 이전 세대의 기록은 그대로 보존했습니다."
}

# An approval acts only on the plan that the status query shows for this very state.
chain_recovery_apply_replan() { # 0 nothing applied, 3 applied, 1 a started transition could not be completed
  local token="$LAUNCH_ROOT/.claude/ALLOW_CHAIN_RECOVERY_REPLAN" want status key rc
  [ -e "$token" ] || [ -L "$token" ] || return 0
  if [ -f "$token" ] && [ ! -L "$token" ] && want="$(cat "$token")" && [[ "$want" =~ ^[0-9a-f]{64}$ ]] && cmp -s "$token" <(printf '%s\n' "$want") &&
     status="$(chain_recovery_status)"; then
    for key in replan release; do
      [ "$(jq -r --arg k "$key" '.[$k].id // ""' <<< "$status")" = "$want" ] || continue
      rc=0; chain_recovery_supersede "$(jq -cS --arg k "$key" '.[$k].plan' <<< "$status")" "$token" || rc=$?
      [ "$rc" != 0 ] || return 3
      ! chain_recovery_supersede_open >/dev/null || return 1
      break
    done
  fi
  log "[WARN] $token 의 승인은 지금 보이는 후속·해제 계획과 맞지 않거나 끝나지 않은 작업이 있어 적용하지 않았습니다. 승인 파일과 현재 세대는 그대로입니다."
}

chain_recovery_generation_closed() { # approved directory of a started generation
  local dir="$1" next kind
  [ ! -f "$dir/finished" ] || [ -L "$dir/finished" ] || return 0
  [ -f "$dir/superseded.json" ] && [ ! -L "$dir/superseded.json" ] &&
    read -r next kind < <(jq -r 'select(.version == 1) | "\(.successor) \(.kind)"' "$dir/superseded.json") && [[ "$next" =~ ^[0-9a-f]{64}$ ]] || return 1
  case "$kind" in
    successor) [ -f "${dir%/*}/$next/started" ] && [ ! -L "${dir%/*}/$next/started" ];;
    release) chain_recovery_release_record "${dir##*/}" >/dev/null;;
    *) return 1;;
  esac
}

# If activation published the exact approval and then stopped before moving
# the token, consume only the matching residue. A different token is untouched.
chain_recovery_finish_activation() {
  local dir token="$LAUNCH_ROOT/.claude/ALLOW_CHAIN_RECOVERY" active="$WORK_DIR/recovery/active.json"
  dir="$(chain_recovery_result_dir)"
  if [ ! -e "$dir/started" ] && [ ! -L "$dir/started" ]; then
    ln "$active" "$dir/started" || return 1
  fi
  [ -f "$dir/started" ] && [ ! -L "$dir/started" ] && cmp -s "$active" "$dir/started" || return 1
  if [ ! -e "$dir/consumed.token" ] && [ ! -L "$dir/consumed.token" ] &&
     [ -f "$token" ] && [ ! -L "$token" ] && cmp -s "$token" "$dir/approval.receipt"; then
    mv "$token" "$dir/consumed.token" || return 1
  fi
}

chain_recovery_inputs_same_source() { # canonical activated plan; 1 mismatch, 2 a git read failed without an answer
  local plan="$1" repo head idx expected actual
  expected="$(jq -ceS '.ignored_inputs // []' <<< "$plan")" || return 1
  if [ "$expected" != '[]' ]; then
    actual="$(chain_recovery_ignored_manifest "$(jq -r '.[].path' <<< "$expected")")" || return 1
    [ "$actual" = "$expected" ] || return 1
  fi
  repo="$(pwd -P)" && head="$(git rev-parse --verify HEAD)" &&
    idx="$(compute_index_fingerprint)" || return 2
  jq -e --arg root "$repo" --arg head "$head" --arg idx "$idx"     '.worktree == $root and .head == $head and .index == $idx' <<< "$plan" >/dev/null
}

chain_recovery_inputs_current() { # canonical activated plan; 1 mismatch, 2 a git read failed without an answer
  local binding receipt
  chain_recovery_inputs_same_source "$1" || return "$?"
  binding="$(chain_recovery_contract_binding)" || return 1
  if jq -e --arg b "$binding" '.contract_binding == $b' <<< "$1" >/dev/null; then return 0; fi
  receipt="$(chain_recovery_result_dir)/gap-accepted.json"
  [ -f "$receipt" ] && [ ! -L "$receipt" ] &&
    jq -es --arg plan "$CHAIN_RECOVERY_ID" --arg b "$binding" '
      length==1 and (.[0] | .version==1 and .plan_id==$plan and .binding==$b)' "$receipt" >/dev/null
}
