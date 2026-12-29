#!/usr/bin/env bash
# Worker attempts, answer receipts/history, acceptance and retirement.
# Loaded by ../chain-recovery.sh; definitions only. See README.md.

# A plan that resumes a unit without any attempt binds that absence.
chain_recovery_attempt_absent() { # unit
  local f ud="$WORK_DIR/units/$1"
  [ ! -L "$ud" ] || return 1
  for f in "$ud"/before.tree "$ud"/done.json "$ud"/done-tree.json "$ud"/worker-before.tree "$ud"/worker-after.tree "$ud"/worker-result.json \
      "$ud"/test-fix-*-before.tree "$ud"/test-fix-*-after.tree "$ud"/test-fix-*-result.json; do
    [ ! -e "$f" ] && [ ! -L "$f" ] || return 1
  done
}

# The unit loop can pivot to repair a predecessor before the next
# invocation. Its unused before.tree does not authorize or describe a call.
chain_recovery_rebind_unused_before() { # unit, previously checked current tree
  local id="$1" tree="$2" ud="$WORK_DIR/units/$1" f saved
  [ "$(snapshot_worktree_tree)" = "$tree" ] || return 1
  [ -f "$ud/before.tree" ] && [ ! -L "$ud/before.tree" ] || return 1
  cmp -s "$ud/before.tree" <(printf '%s\n' "$tree") && return 0
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 1
  [ "$tree" = "$(chain_recovery_progress_tree)" ] || return 1
  for f in "$ud"/done.json "$ud"/worker-{before.tree,after.tree,result.json} "$ud"/test-fix-*; do
    case "$f" in *-before.tree|*-after.tree|*-result.json|*/done.json) ;; *) continue;; esac
    [ ! -e "$f" ] && [ ! -L "$f" ] || return 1
  done
  saved="$(mktemp -d "$(chain_recovery_result_dir)/results/$id/unused-before.XXXXXX")" &&
    ln "$ud/before.tree" "$saved/before.tree" &&
    printf '%s\n' "$tree" > "$saved/new.tree" && mv "$saved/new.tree" "$ud/before.tree"
}

chain_recovery_attempt_phase() { # unit, phase
  local path="$(chain_recovery_result_dir)/results/$1/$2"
  [ -f "$path" ] && [ ! -L "$path" ] && cmp -s "$path" <(printf '%s\n' "$CHAIN_RECOVERY_ID")
}

chain_recovery_attempt_mark() { # unit, phase
  local path="$(chain_recovery_result_dir)/results/$1/$2" tmp
  ! [ -L "${path%/*}" ] && mkdir -p "${path%/*}" || return 1
  if [ -e "$path" ] || [ -L "$path" ]; then
    chain_recovery_attempt_phase "$1" "$2"
    return
  fi
  tmp="$(mktemp "$path.XXXXXX")" || return 1
  printf '%s\n' "$CHAIN_RECOVERY_ID" > "$tmp" && mv "$tmp" "$path"
}

# A result file and matching tree alone may have survived retirement or a
# partially accepted worker return. Only a receipt from this recovery attempt
chain_recovery_numbered_acceptances_current() { # unit, dir, observed retry count
  local id="$1" ud="$2" observed="$3" prefix receipt ordinal
  prefix="$(chain_recovery_result_dir)/results/$id/accepted-test-fix-"
  for receipt in "$prefix"*; do
    [ -e "$receipt" ] || [ -L "$receipt" ] || continue
    ordinal="${receipt#"$prefix"}"
    [[ "$ordinal" =~ ^[0-9][0-9]$ ]] &&
      [ "$((10#$ordinal))" -ge 1 ] &&
      [ "$((10#$ordinal))" -le "$observed" ] &&
      chain_recovery_worker_accepted "$id" "test-fix-$ordinal" "$ud" || return 1
  done
}

# can authorize a test-only resume.
chain_recovery_worker_receipt() { # unit, tag, out dir, [delivered gap]
  local id="$1" tag="$2" ud="$3" gap="${4:-}" p hash
  chain_recovery_attempt_phase "$id" attempt.ready || return 1
  ( set -o pipefail
    {
      printf '%s\0' "$CHAIN_RECOVERY_ID" "$id" "$tag"
      for p in "$ud/$tag-before.tree" "$ud/$tag-after.tree" "$ud/$tag-result.json"; do
        [ -f "$p" ] && [ ! -L "$p" ] || return 1
        hash="$(sha256_stdin < "$p")" || return 1
        printf '%s\0' "$hash"
      done
      # The event line is part of the acceptance, not optional metadata.
      if [ -n "$gap" ]; then printf 'answered-gap:%s\0' "$gap"; fi
    } | sha256_stdin
  )
}

# DONE answers reuse the worker slot, so seal their accepted bytes in execution
# order before publishing the live receipt. The live receipt commits to the
# head; each sealed answer commits to the previous one.
chain_recovery_answer_dir() { # unit, [initial to read a retired attempt]
  local id="$1" root
  root="$(chain_recovery_result_dir)/results/$id"
  if [ "${2:-}" != initial ] && chain_recovery_attempt_phase "$id" late.ready; then
    root="$root/late-answers"
  fi
  [ ! -L "$root" ] || return 1
  printf '%s\n' "$root"
}

# A superseded checkpoint may still name the earlier approved answer. Only
# the sealed, completed attempt can establish that this is not a pending send.
chain_recovery_gap_retired() { # unit, event
  local id="$1" event="$2" dir path record root gap md digest
  chain_recovery_attempt_phase "$id" late.ready && chain_recovery_late_archive_valid "$id" || return 1
  root="$(chain_recovery_answer_dir "$id" initial)" || return 1
  [ ! -L "$root/late-retired" ] || return 1
  path="$root/late-retired/accepted-worker"
  [ -f "$path" ] && [ ! -L "$path" ] &&
    jq -es --arg h "$(sha256_stdin < "$path")" 'length==1 and .[0].previous_worker_receipt==$h' "$root/late.json" >/dev/null || return 1
  record="$(sed -n '2p' "$path")" || return 1
  gap="${record#answered-gap:}"
  [[ "$record" == "answered-gap:$event:"* ]] &&
    md="$(chain_recovery_answer_snapshot "$id" "$event" "" initial)" &&
    digest="$(jq -er .receipt <<< "$md")" &&
    digest="$(chain_recovery_answer_live_digest "$id" "$gap" "$digest" initial)" &&
    cmp -s "$path" <(printf '%s\n%s\n' "$digest" "$record")
}

chain_recovery_open_worker_gap() { # unit
  [ "$(doc_gap_next_step)" = WORKER_PENDING ] &&
    [ "$(doc_gap_field '.origin')" = worker ] &&
    [ "$(doc_gap_field '.unit_id')" = "$1" ] &&
    ! chain_recovery_gap_retired "$1" "$(doc_gap_field '.event_id')"
}

chain_recovery_preserve_initial_worker() { # unit, live unit dir
  local id="$1" ud="$2" root prefix path tmp f
  root="$(chain_recovery_answer_dir "$id")" || return 1
  prefix="$root/initial-worker"
  path="$(chain_recovery_result_dir)/results/$id/accepted-worker"
  [ ! -L "$path" ] && [ ! -L "$prefix" ] || return 1
  if [ ! -e "$path" ]; then
    # No receipt is legitimate only when the live worker really asked a
    # question. Never discard a DONE (or missing/damaged) reusable slot.
    [ ! -e "$prefix" ] &&
      [ "$(chain_recovery_fold_fix_status "$id" "$ud" worker)" = UNDECIDED ]
    return
  fi
  [ -f "$path" ] || return 1
  # A prior answer already includes its original worker (if any).
  [ "$(wc -l < "$path")" -eq 1 ] || return 0
  if [ -d "$prefix" ]; then
    chain_recovery_initial_worker_digest "$id" "$(cat "$path")" >/dev/null
    return
  fi
  chain_recovery_worker_accepted "$id" worker "$ud" &&
    jq -es 'length==1 and .[0].status=="DONE"' "$ud/worker-result.json" >/dev/null || return 1
  mkdir -p "$root" || return 1
  tmp="$(mktemp -d "$root/initial-staging.XXXXXX")" || return 1
  for f in worker-before.tree worker-after.tree worker-result.json; do
    cp -- "$ud/$f" "$tmp/$f" || return 1
  done
  mv -- "$tmp" "$prefix"
}

chain_recovery_initial_worker_digest() { # unit, expected integrated receipt
  local id="$1" expected="$2" root d
  root="$(chain_recovery_answer_dir "$id")" || return 1
  root="$root/initial-worker"
  [ ! -L "$root" ] && [ -d "$root" ] &&
    d="$(chain_recovery_worker_receipt "$id" worker "$root")" &&
    [ "$d" = "$expected" ] &&
    jq -es 'length==1 and .[0].status=="DONE"' "$root/worker-result.json" >/dev/null
}

chain_recovery_answer_initial_current() { # unit, initial receipt or empty
  local id="$1" expected="$2" root
  if [ -n "$expected" ]; then
    chain_recovery_initial_worker_digest "$id" "$expected"
  else
    root="$(chain_recovery_answer_dir "$id")" || return 1
    [ ! -e "$root/initial-worker" ] && [ ! -L "$root/initial-worker" ]
  fi
}

chain_recovery_answer_snapshot() { # unit, event, [expected seal hash]
  local id="$1" event="$2" expected="${3:-}" root meta gap digest gap_binding witness desc
  [[ "$event" =~ ^[a-zA-Z0-9_-]+$ ]] || return 1
  root="$(chain_recovery_answer_dir "$id" "${4:-}")" || return 1
  root="$root/answer-$event"
  meta="$root/answer.json"
  [ -d "$root" ] && [ ! -L "$root" ] && [ -f "$meta" ] && [ ! -L "$meta" ] || return 1
  [ -z "$expected" ] || [ "$(sha256_stdin < "$meta")" = "$expected" ] || return 1
  gap="$(jq -ers --arg e "$event" '
    select(length==1) | .[0] | select(.version==1 and .event==$e and
      (.previous==null or (.previous|type=="object" and
        (.event|type=="string" and test("^[a-zA-Z0-9_-]+$")) and
        (.sha|type=="string" and test("^[0-9a-f]{64}$"))))) |
    .gap | select(type=="string" and test("^[a-zA-Z0-9_-]+:[0-9a-f]{64}:(worker|test-fix-[0-9]{2})$"))' "$meta")" || return 1
  # Strip the source tag before checking the historical contract binding.
  gap_binding="${gap#*:}"; gap_binding="${gap_binding%:*}"
  [ "${gap%%:*}" = "$event" ] &&
    witness="$(chain_recovery_gap_approval_digest "$event" "$gap_binding")" &&
    jq -es --arg w "$witness" 'length==1 and .[0].question_sha256==$w' "$meta" >/dev/null &&
    chain_recovery_gap_dispatched_current "$id" "$gap" &&
    desc="$(jq -ces 'select(length==1) | .[0].event' "$(chain_recovery_result_dir)/gap-$event.json")" &&
    chain_recovery_gap_predecessors_current "$id" "$desc" &&
    digest="$(chain_recovery_worker_receipt "$id" worker "$root" "$gap")" &&
    jq -es --arg r "$digest" 'length==1 and .[0].receipt==$r' "$meta" >/dev/null &&
    jq -es 'length==1 and .[0].status=="DONE"' "$root/worker-result.json" >/dev/null || return 1
  cat "$meta"
}

chain_recovery_answer_live_digest() { # unit, delivered gap, unsealed receipt digest
  local id="$1" gap="$2" digest="$3" event root meta sha
  event="${gap%%:*}"
  root="$(chain_recovery_answer_dir "$id" "${4:-}")" || return 1
  root="$root/answer-$event"
  meta="$(chain_recovery_answer_snapshot "$id" "$event" "" "${4:-}")" || return 1
  jq -es --arg g "$gap" --arg h "$digest"     'length==1 and .[0].gap==$g and .[0].receipt==$h' <<< "$meta" >/dev/null || return 1
  sha="$(sha256_stdin < "$root/answer.json")" || return 1
  printf '%s\0%s\0' "$digest" "$sha" | sha256_stdin
}

chain_recovery_answer_inventory() { # unit, linked event IDs
  local id="$1" dir path event expected item
  shift
  dir="$(chain_recovery_answer_dir "$id")" || return 1
  for path in "$dir"/answer-*; do
    [ -e "$path" ] || [ -L "$path" ] || continue
    case "${path##*/}" in answer-staging.*) continue;; esac
    event="${path##*/answer-}"
    expected=0
    for item in "$@"; do [ "$item" != "$event" ] || expected=1; done
    [ "$expected" -eq 1 ] || return 1
  done
}

# At this point worker-result may already hold the new result. Verify the
# preceding receipt against its sealed bytes rather than against this slot.
chain_recovery_answer_previous() { # unit
  local id="$1" dir path record gap event meta digest previous_sha
  dir="$(chain_recovery_answer_dir "$id")" || return 1
  path="$(chain_recovery_result_dir)/results/$id/accepted-worker"
  if [ ! -e "$path" ] && [ ! -L "$path" ]; then
    chain_recovery_answer_initial_current "$id" "" &&
      chain_recovery_answer_inventory "$id" || return 1
    printf 'null\n'; return
  fi
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  record="$(sed -n '2p' "$path")" || return 1
  if [ -z "$record" ]; then
    grep -Exq '[0-9a-f]{64}' "$path" && [ "$(wc -l < "$path")" -eq 1 ] &&
      chain_recovery_answer_inventory "$id" &&
      chain_recovery_initial_worker_digest "$id" "$(cat "$path")" || return 1
    printf 'null\n'; return
  fi
  [[ "$record" =~ ^answered-gap:([a-zA-Z0-9_-]+):[0-9a-f]{64}:(worker|test-fix-[0-9][0-9])$ ]] || return 1
  event="${BASH_REMATCH[1]}"; gap="${record#answered-gap:}"
  meta="$(chain_recovery_answer_snapshot "$id" "$event")" &&
    digest="$(jq -er .receipt <<< "$meta")" &&
    digest="$(chain_recovery_answer_live_digest "$id" "$gap" "$digest")" &&
    cmp -s "$path" <(printf '%s\n%s\n' "$digest" "$record") &&
    previous_sha="$(sha256_stdin < "$dir/answer-$event/answer.json")" || return 1
  local first="$event" cur="$event" sha="$previous_sha" seen=() prior
  while [ -n "$cur" ]; do
    for prior in ${seen[@]+"${seen[@]}"}; do [ "$cur" != "$prior" ] || return 1; done
    seen+=("$cur")
    meta="$(chain_recovery_answer_snapshot "$id" "$cur" "$sha")" &&
      cur="$(jq -r '.previous.event // ""' <<< "$meta")" &&
      sha="$(jq -r '.previous.sha // ""' <<< "$meta")" || return 1
  done
  local initial
  initial="$(jq -er '.initial // ""' <<< "$meta")" &&
    chain_recovery_answer_initial_current "$id" "$initial" &&
    chain_recovery_answer_inventory "$id" "${seen[@]}" || return 1
  jq -nc --arg e "$first" --arg h "$previous_sha" '{event:$e,sha:$h}'
}

chain_recovery_answer_seal() { # unit, live unit dir, delivered gap, receipt
  local id="$1" ud="$2" gap="$3" receipt="$4" event dir root previous tmp file initial="" live binding witness
  event="${gap%%:*}"
  dir="$(chain_recovery_answer_dir "$id")" || return 1
  mkdir -p "$dir" || return 1
  root="$dir/answer-$event"
  [ ! -e "$root" ] && [ ! -L "$root" ] || return 1
  previous="$(chain_recovery_answer_previous "$id")" || return 1
  binding="${gap#*:}"; binding="${binding%:*}"
  witness="$(chain_recovery_gap_approval_digest "$event" "$binding")" || return 1
  tmp="$(mktemp -d "$dir/answer-staging.XXXXXX")" || return 1
  for file in worker-before.tree worker-after.tree worker-result.json; do
    cp -- "$ud/$file" "$tmp/$file" || return 1
  done
  if [ "$previous" = null ] && [ -d "$dir/initial-worker" ]; then
    live="$(chain_recovery_result_dir)/results/$id/accepted-worker"
    initial="$(cat "$live")" && chain_recovery_initial_worker_digest "$id" "$initial" || return 1
  fi
  jq -nc --arg e "$event" --arg g "$gap" --arg r "$receipt" --argjson p "$previous" --arg initial "$initial" --arg w "$witness" \
    '{version:1,event:$e,gap:$g,receipt:$r,previous:$p,initial:$initial,question_sha256:$w}' > "$tmp/answer.json" &&
    mv -- "$tmp" "$root"
}

chain_recovery_accept_worker() { # unit, tag, dir, [delivered gap event:contract-binding:source-tag]
  local path receipt tmp event="${4:-}"
  receipt="$(chain_recovery_worker_receipt "$@")" || return 1
  path="$(chain_recovery_result_dir)/results/$1/accepted-$2"
  [ ! -L "$path" ] || return 1
  [ -z "$event" ] || [[ "$event" =~ ^[a-zA-Z0-9_-]+:[0-9a-f]{64}(:worker|:test-fix-[0-9][0-9])?$ ]] || return 1
  if [ -n "$event" ]; then
    [ "$2" = worker ] &&
      chain_recovery_answer_seal "$1" "$3" "$event" "$receipt" &&
      receipt="$(chain_recovery_answer_live_digest "$1" "$event" "$receipt")" || return 1
  fi
  tmp="$(mktemp "$path.XXXXXX")" || return 1
  {
    printf '%s\n' "$receipt"
    [ -z "$event" ] || printf 'answered-gap:%s\n' "$event"
  } > "$tmp" && mv "$tmp" "$path"
}

chain_recovery_worker_accepted() { # unit, tag, dir, [required gap event:contract-binding:source-tag]
  local path receipt record approval_event approval_binding accepted_gap="" event="${4:-}"
  path="$(chain_recovery_result_dir)/results/$1/accepted-$2"
  [ -f "$path" ] && [ ! -L "$path" ] || return 1
  record="$(sed -n '2p' "$path")" || return 1
  if [ -n "$record" ]; then
    [[ "$record" =~ ^answered-gap:([a-zA-Z0-9_-]+):([0-9a-f]{64})(:worker|:test-fix-[0-9][0-9])?$ ]] || return 1
    approval_event="${BASH_REMATCH[1]}"; approval_binding="${BASH_REMATCH[2]}"
    chain_recovery_gap_approval_current "$approval_event" "$approval_binding" || return 1
    accepted_gap="${record#answered-gap:}"
  fi
  receipt="$(chain_recovery_worker_receipt "$1" "$2" "$3" "$accepted_gap")" || return 1
  if [ -n "$accepted_gap" ]; then
    [ "$2" = worker ] && receipt="$(chain_recovery_answer_live_digest "$1" "$accepted_gap" "$receipt")" || return 1
  fi
  if [ -n "$event" ]; then
    [[ "$event" =~ ^[a-zA-Z0-9_-]+:[0-9a-f]{64}(:worker|:test-fix-[0-9][0-9])?$ ]] &&
      cmp -s "$path" <(printf '%s\nanswered-gap:%s\n' "$receipt" "$event")
  else
    # One-line receipts remain valid for the normal acceptance check,
    # but never prove that a subsequently approved answer was delivered.
    awk -F: -v digest="$receipt" '
      NR==1 {valid=($0==digest)}
      NR==2 {valid=(valid && $1=="answered-gap" &&
        $2 ~ /^[a-zA-Z0-9_-]+$/ && $3 ~ /^[0-9a-f]+$/ && length($3)==64 &&
        (NF==3 || (NF==4 && $4 ~ /^(worker|test-fix-[0-9][0-9])$/)))}
      END {exit !(valid && NR<=2)}' "$path"
  fi
}

# A worker turn may contribute to the fold only through its immutable
# acceptance receipt. An intentionally skipped UNDECIDED is not a missing,
# malformed, or unaccepted DONE: verify its separately recorded question.
chain_recovery_fold_fix_status() { # unit, dir, worker or numbered tag
  local id="$1" ud="$2" tag="$3" dir src status receipt hash before witness
  dir="$(chain_recovery_result_dir)"
  src="$ud/$tag-result.json"; receipt="$dir/results/$id/accepted-$tag"
  [ -f "$src" ] && [ ! -L "$src" ] || return 1
  status="$(jq -ers 'select(length==1) | .[0].status | select(.=="DONE" or .=="UNDECIDED")' "$src")" || return 1
  if [ "$status" = DONE ]; then
    chain_recovery_worker_accepted "$id" "$tag" "$ud" || return 1
  else
    [ ! -e "$receipt" ] && [ ! -L "$receipt" ] &&
      [ -f "$ud/$tag-after.tree" ] && [ ! -L "$ud/$tag-after.tree" ] || return 1
    hash="$(sha256_stdin < "$src")" && before="$(cat "$ud/$tag-after.tree")" || return 1
    for witness in "$dir"/gap-*.json; do
      chain_recovery_current_gap_witness "$id" "$witness" || continue
      if jq -es --arg p "$CHAIN_RECOVERY_ID" --arg u "$id" --arg r "$src" --arg h "$hash" --arg b "$before" '
        length==1 and (.[0] | .version==1 and .plan_id==$p and .result_sha==$h and
          .event.origin=="worker" and .event.unit_id==$u and .event.result==$r and .event.source_tree==$b)' "$witness" >/dev/null; then
        printf 'UNDECIDED\n'
        return 0
      fi
    done
    return 1
  fi
  printf 'DONE\n'
}

# Determine where an accepted answer belongs among the numbered turns.
chain_recovery_answer_event_ordinal() { # unit, dir, observed retries, event, source tag
  local id="$1" ud="$2" fixes="$3" event="$4" tag="$5" dir witness src hash before i
  dir="$(chain_recovery_result_dir)"
  if [ "$tag" = worker ]; then
    tag="$(chain_recovery_gap_numbered_ancestor "$id" "$ud" "$event")" || return 1
  else
    witness="$dir/gap-$event.json"
    src="$ud/$tag-result.json"
    chain_recovery_current_gap_witness "$id" "$witness" &&
      [ -f "$src" ] && [ ! -L "$src" ] &&
      [ -f "$ud/$tag-after.tree" ] && [ ! -L "$ud/$tag-after.tree" ] &&
      jq -es 'length==1 and .[0].status=="UNDECIDED"' "$src" >/dev/null || return 1
    hash="$(sha256_stdin < "$src")" && before="$(cat "$ud/$tag-after.tree")" || return 1
    jq -es --arg p "$CHAIN_RECOVERY_ID" --arg e "$event" --arg u "$id" --arg r "$src" --arg h "$hash" --arg b "$before" '
      length==1 and (.[0] | .version==1 and .plan_id==$p and .result_sha==$h and
        .event.event_id==$e and .event.origin=="worker" and .event.unit_id==$u and
        .event.result==$r and .event.source_tree==$b)' "$witness" >/dev/null || return 1
  fi
  if [ -z "$tag" ]; then printf '0
'; return; fi
  [[ "$tag" =~ ^test-fix-([0-9][0-9])$ ]] || return 1
  i="$((10#${BASH_REMATCH[1]}))"
  [ "$i" -gt 0 ] && [ "$i" -le "$fixes" ] || return 1
  printf '%s\n' "$i"
}

# Walk the receipt-bound history and return oldest first. Each prior link
# identifies exact bytes rather than inferring past answers from a glob.
chain_recovery_answer_history() { # unit, dir, observed retries, head event
  local id="$1" ud="$2" fixes="$3" event="$4" root meta sha="" gap tag ord last="$3" i
  local records=() seen=() prior
  root="$(chain_recovery_answer_dir "$id")" || return 1
  while [ -n "$event" ]; do
    for prior in ${seen[@]+"${seen[@]}"}; do [ "$event" != "$prior" ] || return 1; done
    seen+=("$event")
    meta="$(chain_recovery_answer_snapshot "$id" "$event" "$sha")" &&
      gap="$(jq -er .gap <<< "$meta")" &&
      tag="${gap##*:}" &&
      ord="$(chain_recovery_answer_event_ordinal "$id" "$ud" "$fixes" "$event" "$tag")" || return 1
    [ "$ord" -le "$last" ] || return 1
    last="$ord"
    records+=("$ord"$'\t'"$root/answer-$event/worker-result.json")
    event="$(jq -r '.previous.event // ""' <<< "$meta")" &&
      sha="$(jq -r '.previous.sha // ""' <<< "$meta")" || return 1
  done
  chain_recovery_answer_inventory "$id" "${seen[@]}" || return 1
  local initial
  initial="$(jq -er '.initial // ""' <<< "$meta")" || return 1
  chain_recovery_answer_initial_current "$id" "$initial" || return 1
  if [ -n "$initial" ]; then
    printf '0\t%s\n' "$root/initial-worker/worker-result.json"
  fi
  for ((i=${#records[@]}-1; i>=0; i--)); do printf '%s\n' "${records[$i]}"; done
}

# Compatibility helper for existing inspection. The execution fold uses
# the entire history, not just the latest answer's ordinal.
chain_recovery_answer_fix_ordinal() { # unit, dir, observed retries
  local id="$1" ud="$2" fixes="$3" path record history
  path="$(chain_recovery_result_dir)/results/$id/accepted-worker"
  chain_recovery_worker_accepted "$id" worker "$ud" || return 1
  record="$(sed -n '2p' "$path")" || return 1
  if [[ "$record" =~ ^answered-gap:([a-zA-Z0-9_-]+): ]]; then
    history="$(chain_recovery_answer_history "$id" "$ud" "$fixes" "${BASH_REMATCH[1]}")" || return 1
    tail -n1 <<< "$history" | cut -f1
  else
    printf '0
'
  fi
}

chain_recovery_validated_context_inputs() { # unit, dir, observed retries
  local id="$1" ud="$2" fixes="$3" head record history i tag status n f
  local inputs=() ordinals=() answers=() j=0
  head="$(chain_recovery_result_dir)/results/$id/accepted-worker"
  chain_recovery_worker_accepted "$id" worker "$ud" &&
    jq -es 'length==1 and .[0].status=="DONE"' "$ud/worker-result.json" >/dev/null &&
    chain_recovery_numbered_acceptances_current "$id" "$ud" "$fixes" || return 1
  record="$(sed -n '2p' "$head")" || return 1
  if [[ "$record" =~ ^answered-gap:([a-zA-Z0-9_-]+): ]]; then
    history="$(chain_recovery_answer_history "$id" "$ud" "$fixes" "${BASH_REMATCH[1]}")" &&
      [ -n "$history" ] || return 1
    while IFS=$'\t' read -r n f; do ordinals+=("$n"); answers+=("$f"); done <<< "$history"
  else
    chain_recovery_answer_inventory "$id" || return 1
    inputs+=("$ud/worker-result.json")
  fi
  for ((i=0; i<=fixes; i++)); do
    if [ "$i" -ne 0 ]; then
      tag="test-fix-$(printf '%02d' "$i")"
      status="$(chain_recovery_fold_fix_status "$id" "$ud" "$tag")" || return 1
      if [ "$status" = DONE ]; then inputs+=("$ud/$tag-result.json"); fi
      [ "$status" = DONE ] || [ "${#answers[@]}" -gt 0 ] || return 1
    fi
    while [ "$j" -lt "${#answers[@]}" ] && [ "${ordinals[$j]}" = "$i" ]; do
      inputs+=("${answers[$j]}"); j=$((j+1))
    done
  done
  [ "$j" -eq "${#answers[@]}" ] || return 1
  printf '%s\n' "${inputs[@]}"
}

# Compare the live and already-retired halves to the sealed preapproval
# bytes, before advancing a partial move. Only names in the attempt namespace
# are read; this never extracts model-supplied paths to the worktree.
chain_recovery_retirement_inventory_valid() {
  local unit="$1" live="$2" retired="$3" archive="$4" name p f expected actual
  (
    set -o pipefail
    {
      tar -tf "$archive" || exit 1
      for p in "$live" "$retired"; do
        [ ! -L "$p" ] || exit 1
        for f in "$p"/*; do
          [ -e "$f" ] || [ -L "$f" ] || continue
          printf 'units/%s/%s\n' "$unit" "${f##*/}"
        done
      done
    } | LC_ALL=C sort -u | while IFS= read -r name; do
      [[ "$name" == "units/$unit/"* ]] || continue
      name="${name#units/$unit/}"
      case "$name" in
        before.tree|done.json|done-tree.json|worker-before.tree|worker-after.tree|worker-result.json|test-fix-*-before.tree|test-fix-*-after.tree|test-fix-*-result.json) ;;
        *) continue;;
      esac
      [[ "$name" != */* ]] || exit 1
      f="$live/$name"
      [ ! -L "$f" ] && [ ! -L "$retired/$name" ] || exit 1
      if [ -e "$retired/$name" ]; then
        [ ! -e "$f" ] || exit 1
        f="$retired/$name"
      fi
      [ -f "$f" ] || exit 1
      expected="$(set -o pipefail; tar -xOf "$archive" "units/$unit/$name" | sha256_stdin)" || exit 1
      actual="$(sha256_stdin < "$f")" && [ "$actual" = "$expected" ] || exit 1
    done
  )
}

chain_recovery_retire_attempt() { # unit id; active already preserved both trees and evidence
  local id="$1" dir="$WORK_DIR/units/$1" dest f entry
  dest="$(chain_recovery_result_dir)/results/$id"
  [ ! -L "$dir" ] && [ ! -L "$dest" ] || return 1
  if [ -e "$dest/attempt.ready" ] || [ -L "$dest/attempt.ready" ]; then
    chain_recovery_attempt_phase "$id" attempt.ready
    return
  fi
  if ! chain_recovery_attempt_phase "$id" retirement.started; then
    local planned actual action
    action="$(chain_recovery_action "$id")" || return 1
    case "$action" in
      rerun|revalidate)
        local text="$dest/text-started.json"
        if [ "$action" = rerun ] && [ -f "$text" ] && [ ! -L "$text" ] && [ -f "$dir/worker-rerun-owed.json" ] &&
           jq -es --slurpfile start "$text" --slurpfile owed "$dir/worker-rerun-owed.json" '
             any(.[]; .requires_worker==true and .reverify_approval_sha256==$start[0].approval and
               .reverify_prior_done_sha256==$start[0].old_done and .n>$start[0].ordinal and
               .reverify_contract==$owed[0].unit_contract_fingerprint)' "$dir/targeted-test.history.jsonl" >/dev/null; then
          actual="$(chain_recovery_done_evidence "$id" before-text-check)" || return 1
        else
          actual="$(chain_recovery_done_evidence "$id")" || return 1
        fi;;
      resume) actual="$(chain_recovery_wip_evidence "$id")" || return 1;;
      *) return 1;;
    esac
    planned="$(jq -er --arg id "$id" '.units[] | select(.id == $id) | .prior_evidence' <<< "$CHAIN_RECOVERY_PLAN")" || return 1
    [ "$planned" = "$actual" ] || return 1
  fi
  # An outstanding native request still owns these attempt files.
  [ ! -e "$(native_pending_file)" ] && [ ! -L "$(native_pending_file)" ] || return 1
  (
    set -e
    umask 077
    chain_recovery_attempt_mark "$id" retirement.started || exit 1
    [ ! -L "$dest/retired" ] && mkdir -p "$dest/retired" || exit 1
    chain_recovery_retirement_inventory_valid "$id" "$dir" "$dest/retired" "$(chain_recovery_result_dir)/unit-evidence.tar" || exit 1
    # Move only the old attempt namespace. Preserve the current contract
    # snapshot, numbered test logs and worker failure obligations in place.
    for f in "$dir"/before.tree "$dir"/done.json "$dir"/done-tree.json "$dir"/worker-before.tree "$dir"/worker-after.tree \
        "$dir"/worker-result.json "$dir"/test-fix-*-before.tree "$dir"/test-fix-*-after.tree "$dir"/test-fix-*-result.json; do
      [ ! -L "$f" ] || exit 1
      [ -e "$f" ] || continue
      [ -f "$f" ] || exit 1
      entry="$dest/retired/${f##*/}"
      [ ! -e "$entry" ] && [ ! -L "$entry" ] || exit 1
      mv "$f" "$entry" || exit 1
    done
    chain_recovery_retirement_inventory_valid "$id" "$dir" "$dest/retired" "$(chain_recovery_result_dir)/unit-evidence.tar" || exit 1
    chain_recovery_attempt_mark "$id" attempt.ready
  )
}
