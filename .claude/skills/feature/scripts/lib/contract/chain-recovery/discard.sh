#!/usr/bin/env bash
# Terminal abandoned-request proof and retirement without an after-tree.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

# A worker request ends as ABANDONED through discard or an approved contract
# change. Prove that the request of the unit's last worker call is that one, has
# ended and left nothing behind. Whether the current tree still equals the tree
# before the call, and whether a request is open, is judged by the plan: earlier
# units legitimately change the tree before the turn of this unit comes.
chain_recovery_discarded_request() { # unit → stdout: request ID / 1 blocked object
  local id="$1" ud="$WORK_DIR/units/$1" nd="$WORK_DIR/native-agent" record="$WORK_DIR/worker-delivered.json" slot="WORKER|$1|worker"
  local f filter rid candidates='' order label place best=0 chosen='' chosen_label='' unrecorded='' pointer request fields line
  local verdict pre_tree before_tree key root path before start violations same_label=0
  before="$ud/worker-before.tree"
  for f in "$nd" "$nd/abandoned" "$nd/requests" "$record"; do
    [ ! -L "$f" ] || { chain_recovery_blocked STATE_UNREADABLE "$id" worker "$f"; return 1; }
  done
  # Collect from both sides, so that a damaged pointer or request is reported
  # as damaged instead of looking like a missing discard.
  for f in "$nd"/abandoned/*.pending.json "$nd"/requests/*.json; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rid="${f##*/}"
    case "$f" in
      "$nd"/abandoned/*) rid="${rid%.pending.json}"; filter='.slot == $s';;
      *) rid="${rid%.json}"; filter='.slot == $s and .state == "ABANDONED"';;
    esac
    jq -es --arg s "$slot" "length == 1 and (.[0] | $filter)" "$f" >/dev/null 2>&1 || continue
    grep -qxF -- "$rid" <<< "$candidates" || candidates="$candidates$rid"$'\n'
  done
  [ -n "$candidates" ] || { chain_recovery_blocked DISCARD_RECORD_MISSING "$id" worker "$before" "$nd/abandoned"; return 1; }
  order="$(jq -r '.calls | keys_unsorted[]' "$record" 2>/dev/null)" || order=''
  while IFS= read -r rid; do
    [ -n "$rid" ] || continue
    label="$(jq -r '.label | strings' "$nd/requests/$rid.json" 2>/dev/null)" || label=''
    place="$(grep -nxF -- "$label" <<< "$order" | cut -d: -f1)"; place="${place:-0}"
    if [ "$place" = 0 ]; then unrecorded="$unrecorded$rid $label"$'\n'
    elif [ "$place" -gt "$best" ]; then same_label=0; best="$place"; chosen="$rid"; chosen_label="$label"
    elif [ "$place" = "$best" ]; then same_label=1
    fi
  done <<< "$candidates"
  # A request missing from the call record may be the newer one, and its label
  # says nothing about the order (the clock may have moved back). An older
  # recorded discard must not vouch for it, so the unrecorded one is judged and
  # ends in a block.
  read -r rid label <<< "$unrecorded" || true
  if [ -n "$rid" ]; then chosen="$rid"; chosen_label="$label"; fi
  rid="$chosen"; pointer="$nd/abandoned/$rid.pending.json"; request="$nd/requests/$rid.json"
  for f in "$pointer" "$request"; do
    if [ ! -e "$f" ] && [ ! -L "$f" ]; then chain_recovery_blocked DISCARD_RECORD_MISSING "$id" worker "$f"; return 1; fi
    if [ -L "$f" ] || [ ! -f "$f" ]; then chain_recovery_blocked STATE_UNREADABLE "$id" worker "$f"; return 1; fi
  done
  fields="$(jq -rn --slurpfile p "$pointer" --slurpfile r "$request" --arg id "$rid" --arg s "$slot" --arg feature "${CONTRACT_FEATURE_ID:-${FEATURE_ID:-}}" '
    if ($p | length) != 1 or ($r | length) != 1 or ($p[0] | type) != "object" or ($r[0] | type) != "object" then error("not one record") else . end
    | $p[0] as $p | $r[0] as $r
    | if $p.request_id == $id and $r.request_id == $id and $p.role == "WORKER" and $r.role == "WORKER" and $p.slot == $s and $r.slot == $s
        and ($r.request_path | type) == "string" and $p.request_path == $r.request_path and $r.backend == "claude_native" and $r.state == "ABANDONED"
        and (($r.feature_id // "") as $f | $f == "" or $f == $feature)
        and ($r.label | type == "string" and test("^worker-[0-9]{8}-[0-9]{6}$"))
      then "MATCH", $r.label, ($r.pre_tree | tostring), ($r.pre_state | if type == "object" then .before_tree else null end | tostring),
        ($r.session_key | tostring), ($r.worktree_root | tostring), $r.request_path
      else "MISMATCH" end' 2>/dev/null)" || { chain_recovery_blocked STATE_UNREADABLE "$id" worker "$pointer" "$request"; return 1; }
  { IFS= read -r verdict; IFS= read -r label; IFS= read -r pre_tree; IFS= read -r before_tree; IFS= read -r key; IFS= read -r root; IFS= read -r path; } <<< "$fields" || true
  if [ "$verdict" != MATCH ] || [ "$(cd "$root" 2>/dev/null && pwd -P)" != "$(pwd -P)" ] ||
     [ "${path##*/}" != "$rid.json" ] || [ "$(cd "${path%/*}" 2>/dev/null && pwd -P)" != "$(cd "$nd/requests" && pwd -P)" ]; then
    chain_recovery_blocked DISCARD_RECORD_MISMATCH "$id" worker "$pointer" "$request"; return 1
  fi
  if [ -e "$ud/worker-result.json" ] || [ -L "$ud/worker-result.json" ]; then
    chain_recovery_blocked DISCARD_RECORD_MISMATCH "$id" worker "$ud/worker-result.json" "$request"; return 1
  fi
  start="$(cat "$ud/before.tree")"
  if ! [[ "$pre_tree" =~ ^[0-9a-f]{40,64}$ ]] || [ "$before_tree" != "$pre_tree" ] || [ "$(cat "$before")" != "$pre_tree" ] ||
     ! git cat-file -e "$pre_tree^{tree}" 2>/dev/null || ! git cat-file -e "$start^{tree}" 2>/dev/null; then
    chain_recovery_blocked TREE_MISMATCH "$id" worker "$before" "$request" "$ud/before.tree"; return 1
  fi
  if [ "$start" != "$pre_tree" ]; then
    [ -f "$ud/scope.json" ] && [ ! -L "$ud/scope.json" ] && feature_scope_valid_file "$ud/scope.json" &&
      line="$(read_worker_baseline_tree)" &&
      violations="$(SCOPE_MANIFEST_OVERRIDE="$ud/scope.json" feature_scope_violations "$start" "$pre_tree" "$line")" ||
      { chain_recovery_blocked STATE_UNREADABLE "$id" worker "$ud/scope.json"; return 1; }
    [ -z "$violations" ] || { chain_recovery_blocked TREE_MISMATCH "$id" worker "$ud/before.tree" "$before" "$ud/scope.json"; return 1; }
  fi
  f="$nd/results/$rid.capture.json"
  local end_rc=0
  chain_recovery_request_ended "$request" "$f" || end_rc=$?
  case "$end_rc" in
    0) ;;
    1) chain_recovery_blocked REQUEST_MAY_BE_RUNNING "$id" worker "$request" "$f"; return 1;;
    *) chain_recovery_blocked STATE_UNREADABLE "$id" worker "$request" "$f"; return 1;;
  esac
  verdict="$(jq -rs --argjson v "$DELIVERY_RECORD_VERSION" --arg l "$label" --arg k "$key" --arg u "$id" "$DELIVERY_RECORD_VALID_JQ"'
    if length != 1 or (.[0] | record_valid | not) then "MISSING" else
      (.[0].calls // {}) as $c | ($c | keys_unsorted) as $order | ($order | index($l)) as $i
      | if $i == null or $c[$l].session_key != $k then "MISSING"
        elif ($c[$l] | if has("issued") then .issued else 1 end) != 1 or any($order[$i + 1:][]; $c[.] | (has("unit") | not) or .unit == $u) then "LATER"
        elif ($c[$l] | has("unit") and .unit != $u) then "MISMATCH" else "LAST" end end' "$record" 2>/dev/null)" || verdict=MISSING
  [ "$verdict" != LAST ] || [ "$same_label" = 0 ] || verdict=LATER
  case "$verdict" in
    LAST) printf '%s' "$rid";;
    LATER) chain_recovery_blocked LATER_ATTEMPT "$id" worker "$record" "$request"; return 1;;
    MISMATCH) chain_recovery_blocked DISCARD_RECORD_MISMATCH "$id" worker "$record" "$request"; return 1;;
    *) chain_recovery_blocked CALL_RECORD_MISSING "$id" worker "$record" "$request"; return 1;;
  esac
}

# Only terminal attempts may be retired. A before-tree with no after-tree is an
# uncertain outcome, unless the records prove that this very worker request was
# discarded. A test-fix attempt has no such proof.
chain_recovery_wip_evidence() { # id → stdout: digest / 1 blocked object
  local id="$1" dir="$WORK_DIR/units/$1" f tag name digest rid nd="$WORK_DIR/native-agent"
  local parts=() files=()
  [ -f "$dir/before.tree" ] && [ ! -L "$dir" ] && [ ! -L "$dir/before.tree" ] && digest="$(sha256_stdin < "$dir/before.tree")" ||
    { chain_recovery_blocked STATE_UNREADABLE "$id" '' "$dir/before.tree"; return 1; }
  parts=("$digest")
  for f in "$dir"/worker-before.tree "$dir"/test-fix-*-before.tree; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    tag="${f%-before.tree}"; name="${tag##*/}"
    for f in "$tag-before.tree" "$tag-after.tree" "$tag-result.json"; do
      if [ -L "$f" ] || { [ -e "$f" ] && [ ! -f "$f" ]; }; then chain_recovery_blocked STATE_UNREADABLE "$id" "$name" "$f"; return 1; fi
    done
    if [ -f "$tag-after.tree" ]; then
      parts+=("$name"); files=("$tag-before.tree" "$tag-after.tree" "$tag-result.json")
    elif [ "$name" = worker ]; then
      rid="$(chain_recovery_discarded_request "$id")" || { printf '%s\n' "$rid"; return 1; }
      parts+=(discarded-worker); files=("$tag-before.tree" "$nd/abandoned/$rid.pending.json" "$nd/requests/$rid.json")
    else
      chain_recovery_blocked TEST_FIX_UNFINISHED "$id" "$name" "$tag-before.tree" "$tag-after.tree"; return 1
    fi
    for f in "${files[@]}"; do
      digest=missing
      [ ! -f "$f" ] || digest="$(sha256_stdin < "$f")" || { chain_recovery_blocked STATE_UNREADABLE "$id" "$name" "$f"; return 1; }
      parts+=("$digest")
    done
  done
  [ "${#parts[@]}" -gt 1 ] || { chain_recovery_blocked DISCARD_RECORD_MISSING "$id" '' "$dir/before.tree" "$dir/worker-before.tree"; return 1; }
  printf '%s\0' "${parts[@]}" | sha256_stdin
}

# Retirement moves the before-tree out of the live attempt. The call still used
# one slot if the native Agent actually ran. Deduplicate by request, not files.
chain_recovery_discarded_calls() { # unit, [all generations] → executed request IDs
  local id="$1" marker rid request capture root owner seen='[]' dirs=()
  if [ "${2:-}" = all ]; then dirs=("$WORK_DIR"/recovery/approved/*/results/"$id"/discarded)
  else dirs=("$(chain_recovery_result_dir)/results/$id/discarded"); fi
  for root in "${dirs[@]}"; do
    [ ! -L "$root" ] || return 1
    for marker in "$root"/*/worker-before.tree; do
      [ -e "$marker" ] || [ -L "$marker" ] || continue
      [ -f "$marker" ] && [ ! -L "$marker" ] && [ ! -L "${marker%/*}" ] || return 1
      rid="${marker%/*}"; rid="${rid##*/}"
      [[ "$rid" =~ ^[A-Za-z0-9_-]+$ ]] || return 1
      request="$WORK_DIR/native-agent/requests/$rid.json"; capture="$WORK_DIR/native-agent/results/$rid.capture.json"
      chain_recovery_request_ended "$request" "$capture" || return 1
      owner="$(jq -er .worktree_root "$request")" && [ "$(cd "$owner" 2>/dev/null && pwd -P)" = "$(pwd -P)" ] || return 1
      jq -es --arg rid "$rid" --arg slot "WORKER|$id|worker" --arg tree "$(cat "$marker")" \
        --arg feature "${CONTRACT_FEATURE_ID:-${FEATURE_ID:-}}" '
        length==1 and (.[0] | .request_id==$rid and .slot==$slot and .role=="WORKER" and
          (.pre_tree | type=="string" and test("^[a-f0-9]{40,64}$")) and .pre_tree==$tree and .pre_state.before_tree==$tree and
          ((.feature_id // "") as $f | $f=="" or $f==$feature))' "$request" >/dev/null || return 1
      if jq -e '.abandoned_from_state=="PREPARED" or (.abandoned_dispatch_evidence | type=="object" and .verdict=="DENIED")' "$request" >/dev/null; then continue; fi
      seen="$(jq -c --arg rid "$rid" '.+[$rid] | unique' <<< "$seen")" || return 1
    done
  done
  printf '%s\n' "$seen"
}

# Only the plain first request of this recovery's attempt may be issued again.
# An accepted result, an answered question or the extra attempt after a late
# failure keeps its own rules, even when its request was discarded.
chain_recovery_retire_discarded_worker() { # unit, after chain_recovery_wip_evidence and the current tree were checked
  local id="$1" ud="$WORK_DIR/units/$1" dest rid f
  dest="$(chain_recovery_result_dir)/results/$id"
  [ ! -L "$dest" ] && chain_recovery_attempt_phase "$id" attempt.ready || return 1
  for f in "$dest"/accepted-* "$dest/late.json" "$dest/late.ready" "$ud"/test-fix-*-before.tree "$ud"/test-fix-*-after.tree "$ud"/test-fix-*-result.json; do
    [ ! -e "$f" ] && [ ! -L "$f" ] || return 1
  done
  ! chain_recovery_open_worker_gap "$id" || return 1
  rid="$(chain_recovery_discarded_request "$id")" &&
    jq -e '(.pre_state.answered_gap_binding // "") == ""' "$WORK_DIR/native-agent/requests/$rid.json" >/dev/null || return 1
  dest="$dest/discarded"
  [ ! -L "$dest" ] && [ ! -L "$dest/$rid" ] && mkdir -p "$dest/$rid" || return 1
  dest="$dest/$rid/worker-before.tree"
  [ ! -e "$dest" ] && [ ! -L "$dest" ] && mv "$ud/worker-before.tree" "$dest"
}

# Shared terminal proof for a discarded native request. It says whether the
# Agent has ended, not whether its result is acceptable or its code is reusable.
# 0 = proven terminal / 1 = may still be running / 2 = malformed evidence.
chain_recovery_request_ended() { # request-json capture-json
  local request="$1" capture="$2" verdict
  [ -f "$request" ] && [ ! -L "$request" ] || return 2
  verdict="$(jq -ers 'if length == 1 and (.[0] | .version == 1 and .backend == "claude_native" and .state == "ABANDONED"
      and (.request_id | type == "string" and length > 0) and (.abandoned_from_state | type == "string" and length > 0))
    then .[0] | if .abandoned_from_state == "PREPARED" or (.abandoned_dispatch_evidence | type == "object" and .verdict == "DENIED") then "NOT_SENT" else "CAPTURE" end
    else error("invalid abandoned request") end' "$request" 2>/dev/null)" || return 2
  [ "$verdict" != NOT_SENT ] || return 0
  [ -e "$capture" ] || [ -L "$capture" ] || return 1
  [ -f "$capture" ] && [ ! -L "$capture" ] || return 2
  jq -es --slurpfile r "$request" '
    length == 1 and (.[0] | .version == 1 and .request_id == $r[0].request_id
      and (.agent_id | type == "string" and length > 0)
      and (($r[0].owner_session_id // "") as $owner | $owner == "" or .session_id == $owner)
      and (($r[0].dispatch_sha256 // "") as $payload | $payload == "" or .dispatch_sha256_observed == $payload)
      and (($r[0].post_tool.agent_id // "") as $agent | $agent == "" or .agent_id == $agent))' "$capture" >/dev/null 2>&1 || return 2
}

# Pending normally covers unfinished native work. A discarded request is no
# longer pending, but only terminal evidence permits runtime replacement.
chain_recovery_native_unfinished() { # absolute-work-dir feature-id → one line per unresolved request
  local nd="$1/native-agent" feature="$2" f rid state root owner rc
  [ ! -L "$nd" ] && [ ! -L "$nd/requests" ] && [ ! -L "$nd/results" ] || return 1
  for f in "$nd"/requests/*.json; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    [ -f "$f" ] && [ ! -L "$f" ] || return 1
    state="$(jq -ers 'if length == 1 and (.[0] | type == "object" and (.state | type) == "string") then .[0].state else error("invalid native request") end' "$f" 2>/dev/null)" || return 1
    [ "$state" = ABANDONED ] || continue
    root="$(jq -r '.worktree_root // ""' "$f")"; owner="$(jq -r '.feature_id // ""' "$f")"
    # Foreign historical records do not block this feature. Unreadable identity
    # cannot prove that the request belongs elsewhere and must remain a hold.
    [ -z "$owner" ] || [ "$owner" = "$feature" ] || continue
    [ -n "$root" ] || return 1
    root="$(cd "$root" 2>/dev/null && pwd -P)" || return 1
    [ "$root" = "$(pwd -P)" ] || continue
    rid="$(jq -r '.request_id // ""' "$f")"
    [ "$rid.json" = "${f##*/}" ] || return 1
    rc=0; chain_recovery_request_ended "$f" "$nd/results/$rid.capture.json" || rc=$?
    case "$rc" in
      0) ;;
      1) printf '종료가 확인되지 않은 폐기 native 요청이 있다(%s): %s — 해당 Agent의 종료 캡처를 확인한 뒤 재결속한다\n' "$rid" "$f";;
      *) printf '폐기 native 요청의 종료 근거를 읽을 수 없다(%s): %s\n' "$rid" "$f";;
    esac
  done
}
