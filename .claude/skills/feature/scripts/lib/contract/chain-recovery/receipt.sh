#!/usr/bin/env bash
# Durable PASS receipts: schema, publication, integrity and current-check proof.
# Loaded by ../chain-recovery.sh; definitions and receipt predicate only. See README.md.
source "$(dirname "${BASH_SOURCE[0]}")/../handoff-recovery.sh" || return $?

# PASS receipts are version 2. Version 1 receipts of earlier runtimes stay valid with the
# fields they have. The contract binding is recorded, not compared: an approved answer
# changes it within a generation, and the completion evidence already pins the unit contract.
CHAIN_RECOVERY_RECEIPT_JQ="$HANDOFF_RECOVERY_ROWS_JQ"'def receipt_fields: ((.version == 1 and (has("lineage_version") | not)) or (.version == 2 and .test_executed == true
  and all(.contract_binding, .unit_contract_fingerprint, .lineage_sha256; type == "string" and test("^[0-9a-f]{64}$"))
  and (.tree | type == "string" and test("^[0-9a-f]{40,64}$"))
  and ((has("lineage_progress_tree") == false and has("lineage_done_tree_sha256") == false) or
    ((.lineage_progress_tree | type == "string" and test("^[0-9a-f]{40,64}$")) and
     (.lineage_done_tree_sha256 | type == "string" and test("^[0-9a-f]{64}$"))))
  and ((has("lineage_version") | not) or (.lineage_version==2 and has("lineage_progress_tree") and has("lineage_done_tree_sha256")))
  and (.run_id | type == "string" and length > 0)
  and (.unit_check == null or (.unit_check | (.path | type == "string") and (.sha256 | type == "string" and test("^[0-9a-f]{64}$"))))))
  and ((has("incoming_handoffs")|not) or (.version==2 and .lineage_version==2
    and (.incoming_handoffs|handoff_rows and length>0)
    and (.unit_check==null or (.unit_check.status=="PASS" and (.unit_check.seq|type=="number" and .>=1))))); '

chain_recovery_write_receipt() { # unit, result directory, done evidence, tree, ignored inputs digest, ignored manifest, run id, log, [checked incoming handoffs]
  local ud="$WORK_DIR/units/$1" dir binding fingerprint sealed progress done_tree lineage check=null hash record incoming
  incoming="$(unit_handoff_normalize_rows "${9:-[]}")" &&
    [ "$incoming" = "$(unit_handoff_recovery_context "$1")" ] &&
    unit_handoff_revalidation_eligible "$1" "$incoming" || return 1
  dir="$(chain_recovery_result_dir)"
  # The lineage digest covers what the reuse stands on: the sealed history, the approved
  # tree, this unit's DONE tree and the accepted progress that leads to the checked tree.
  binding="$(chain_recovery_contract_binding)" && fingerprint="$(jq -er '.fingerprint' "$(unit_contract_dir "$1")/contract.json")" &&
    sealed="$(jq -er '.prior_evidence_sha256' "$dir/seal.json")" && progress="$(chain_recovery_progress_tree)" &&
    done_tree="$(sha256_stdin < "$ud/done-tree.json")" &&
    lineage="$(printf '%s\0' "$CHAIN_RECOVERY_ID" "$1" "$sealed" "$(jq -r .tree <<< "$CHAIN_RECOVERY_PLAN")" "$done_tree" "$progress" "$4" | sha256_stdin)" &&
    hash="$(sha256_stdin < "$8")" || return 1
  if unit_check_configured; then
    check="$(jq -c --arg p "$ud/unit-check/last.json" --arg h "$(sha256_stdin < "$ud/unit-check/last.json")" '{path:$p, seq, status, sha256:$h}' "$ud/unit-check/last.json")" || return 1
    [ "$incoming" = '[]' ] || jq -e '.status=="PASS" and (.seq|type=="number" and .>=1)' <<< "$check" >/dev/null || return 1
  fi
  record="$(jq -ncS --arg id "$CHAIN_RECOVERY_ID" --arg u "$1" --arg binding "$binding" --arg fp "$fingerprint" --arg evidence "$3" --argjson check "$check" \
    --argjson handoffs "$incoming" --arg progress "$progress" --arg done_tree "$done_tree" --arg run "$7" --arg tree "$4" --arg inputs "$5" --argjson observed "$6" --arg log "$8" --arg hash "$hash" \
    '{version:2, id:$id, unit:$u, contract_binding:$binding, unit_contract_fingerprint:$fp, done_evidence:$evidence, lineage_version:2, lineage_progress_tree:$progress, lineage_done_tree_sha256:$done_tree, unit_check:$check,
      tree:$tree, verdict:"PASS", test_executed:true, run_id:$run, ignored_inputs_sha256:$inputs, ignored_inputs:$observed, targeted_test_log:$log, targeted_test_log_sha256:$hash}
      + (if ($handoffs|length)>0 then {incoming_handoffs:$handoffs} else {} end)')" &&
    lineage="$(printf '%s\0' receipt-lineage-v2 "$lineage" "$record" | sha256_stdin)" &&
    jq -nc --argjson record "$record" --arg h "$lineage" '$record+{lineage_sha256:$h}' > "$2/revalidate.json.tmp" &&
    mv "$2/revalidate.json.tmp" "$2/revalidate.json"
}

# The historical seven-field lineage binding is unchanged. Current receipts
# additionally bind their canonical completed record, including the actual run
# id. The explicit format prevents a damaged new digest falling back to legacy.
chain_recovery_receipt_lineage_base() { # unit, receipt, generation -> old lineage digest
  local id="$1" rec="$2" generation="$3" dir plan sealed progress done_tree tree
  dir="$WORK_DIR/recovery/approved/$generation"
  [ -f "$dir/plan.json" ] && [ ! -L "$dir/plan.json" ] && [ -f "$dir/seal.json" ] && [ ! -L "$dir/seal.json" ] || return 1
  plan="$(cat "$dir/plan.json")" && [ "$(printf '%s\n' "$plan" | sha256_stdin)" = "$generation" ] &&
    sealed="$(jq -er '.prior_evidence_sha256' "$dir/seal.json")" &&
    read -r progress done_tree tree < <(jq -er --arg g "$generation" --arg u "$id" '
      select(.id == $g and .unit == $u) | [.lineage_progress_tree,.lineage_done_tree_sha256,.tree] | @tsv' "$rec") || return 1
  printf '%s\0' "$generation" "$id" "$sealed" "$(jq -r .tree <<< "$plan")" "$done_tree" "$progress" "$tree" | sha256_stdin
}

chain_recovery_receipt_lineage() { # unit, receipt; [generation for historical closure]
  local id="$1" rec="$2" generation="${3:-$CHAIN_RECOVERY_ID}" expected ignored record
  [ -f "$rec" ] && [ ! -L "$rec" ] || return 1
  jq -es "$CHAIN_RECOVERY_RECEIPT_JQ"'length == 1 and (.[0] | receipt_fields)' "$rec" >/dev/null || return 1
  ignored="$(jq -ceS '.ignored_inputs | arrays' "$rec")" &&
    jq -e --arg h "$(printf '%s' "$ignored" | sha256_stdin)" '.ignored_inputs_sha256==$h' "$rec" >/dev/null || return 1
  # Old formats retain only the evidence they actually wrote. Never synthesize
  # a run binding or infer a fresh current PASS from these missing fields.
  if jq -e '.version==1 or ((has("lineage_version") | not) and (has("lineage_progress_tree") | not) and (has("lineage_done_tree_sha256") | not))' "$rec" >/dev/null; then return 0; fi
  expected="$(chain_recovery_receipt_lineage_base "$id" "$rec" "$generation")" || return 1
  if jq -e '.lineage_version==2' "$rec" >/dev/null; then
    record="$(jq -cS 'del(.lineage_sha256)' "$rec")" &&
      expected="$(printf '%s\0' receipt-lineage-v2 "$expected" "$record" | sha256_stdin)" || return 1
  fi
  jq -e --arg h "$expected" '.lineage_sha256==$h' "$rec" >/dev/null
}

chain_recovery_receipt_legacy() { # receipt lacks durable run binding
  [ -f "$1" ] && [ ! -L "$1" ] && jq -es 'length==1 and (.[0] |
    .version==1 or (.version==2 and (has("lineage_version") | not)))' "$1" >/dev/null
}

# One required-record predicate for every PASS consumer. Historical closure and
# cancellation omit current completion evidence: later approved unit-contract
# evolution must not rewrite or invalidate a legitimately closed old generation.
chain_recovery_receipt_integrity() { # unit, receipt, [current DONE evidence], [generation]
  local id="$1" rec="$2" prior="${3:-}" generation="${4:-$CHAIN_RECOVERY_ID}" log fingerprint
  [ ! -L "${rec%/*}" ] && chain_recovery_receipt_lineage "$id" "$rec" "$generation" || return 1
  if [ -n "$prior" ] && jq -e '.version==2' "$rec" >/dev/null; then
    fingerprint="$(jq -er '.fingerprint' "$(unit_contract_dir "$id")/contract.json")" &&
      jq -e --arg fp "$fingerprint" '.unit_contract_fingerprint==$fp' "$rec" >/dev/null || return 1
  fi
  log="$(jq -esr --arg id "$generation" --arg u "$id" --arg e "$prior" '
    select(length == 1) | .[0] | select(.id==$id and .unit==$u and .verdict=="PASS"
      and (.done_evidence | type=="string" and test("^[0-9a-f]{64}$")) and ($e=="" or .done_evidence==$e)
      and (.tree | type=="string" and test("^[0-9a-f]{40,64}$"))) | .targeted_test_log | strings' "$rec" 2>/dev/null)" || return 1
  [[ "${log%/*}" == "$WORK_DIR/units/$id" && "${log##*/}" == targeted-test-*.log ]] && [ -f "$log" ] && [ ! -L "$log" ] &&
    [ "$(sha256_stdin < "$log")" = "$(jq -r '.targeted_test_log_sha256' "$rec")" ]
}

# A missing earlier PASS is allowed only for callers about to create one.
chain_recovery_receipt_intact() { # unit, optional receipt, current DONE evidence
  [ -e "$2" ] || [ -L "$2" ] || return 0
  chain_recovery_receipt_integrity "$@"
}

# Before replacing a valid but non-current receipt, retain the exact old bytes.
# Hard links survive the atomic publication of its successor and make retries
# idempotent without inventing another receipt format or treating history as PASS.
chain_recovery_preserve_receipt() { # completed result directory
  local file hash archive
  for file in "$1/revalidate.json" "$1/verdict.json"; do
    [ -e "$file" ] || [ -L "$file" ] || continue
    [ -f "$file" ] && [ ! -L "$file" ] && hash="$(sha256_stdin < "$file")" || return 1
    archive="${file%.json}-prior-$hash.json"
    if [ -e "$archive" ] || [ -L "$archive" ]; then
      [ -f "$archive" ] && [ ! -L "$archive" ] && cmp -s "$file" "$archive" || return 1
    else ln "$file" "$archive" || return 1; fi
  done
}

# A completed current check must still have its unit-check execution evidence.
# Historical last.json can legitimately advance, so this is a current-PASS
# condition, not the historical receipt consistency predicate.
chain_recovery_receipt_check_current() { # unit, receipt
  local check path hash
  check="$(jq -c '.unit_check' "$2")" || return 1
  if [ "$check" = null ]; then
    declare -F unit_check_configured >/dev/null || return 1
    ! unit_check_configured; return
  fi
  path="$(jq -er '.path' <<< "$check")" && hash="$(jq -er '.sha256' <<< "$check")" &&
    [ "$path" = "$WORK_DIR/units/$1/unit-check/last.json" ] && [ -f "$path" ] && [ ! -L "$path" ] &&
    [ "$(sha256_stdin < "$path")" = "$hash" ] || return 1
  if jq -e 'has("incoming_handoffs")' "$2" >/dev/null; then
    jq -es --argjson check "$check" 'length==1 and (.[0] | .status=="PASS" and .seq==$check.seq)' "$path" >/dev/null || return 1
  fi
}
