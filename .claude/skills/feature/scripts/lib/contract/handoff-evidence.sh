#!/usr/bin/env bash
# A handoff key binds the source implementation that owns this DES, not a
# worker generation or the whole feature tree. Use the recorded completion
# tree, never the current working files (which already contain later units).

unit_handoff_source_fingerprint() ( # source-unit DES -> sha256; no stdout on missing evidence
  set -o pipefail
  local source="${1:-}" des="${2:-}" dir at tree records changes change kind path entry meta mode type oid digest
  [[ "$source" =~ ^[0-9]{2,}-[a-z0-9]+(-[a-z0-9]+)*$ && "$des" =~ ^DES-[0-9]{3,}$ ]] || return 1
  dir="$WORK_DIR/units/$source"
  [ -d "$dir" ] && [ ! -L "$dir" ] && [ -f "$dir/done.json" ] && [ ! -L "$dir/done.json" ] &&
    [ -f "$dir/done-tree.json" ] && [ ! -L "$dir/done-tree.json" ] || return 1
  # The caller validates the current contract/completion checkpoint. Also
  # require exactly one matching tree witness; no journal/live-tree fallback.
  at="$(jq -ers --arg id "$source" '
    select(length == 1) | .[0] | select(.version == 2 and .unit_id == $id and
      .worker_status == "DONE" and .targeted_test_status == "PASS")
    | .completed_at | strings | select(length > 0)' "$dir/done.json")" || return 1
  tree="$(jq -ers --arg id "$source" --arg at "$at" '
    select(length == 1) | .[0] | select(.version == 1 and .unit_id == $id and .completed_at == $at)
    | .tree | strings | select(test("^([0-9a-f]{40}|[0-9a-f]{64})$"))' "$dir/done-tree.json")" || return 1
  [ "$(git cat-file -t "$tree" 2>/dev/null)" = tree ] || return 1

  # Sorted source-IMP records for this DES only. Preserve the contents of
  # each entire relevant record, including its behavior and change contract.
  records="$(jq -cSes --arg id "$source" --arg des "$des" "$JQ_PATH_DEFS"'
    select(length == 1) | .[0] as $c
    | ($c.units | map(select(.id == $id)) | select(length == 1) | .[0].implementation_refs) as $own
    | [$c.implementation.points[] | select(.id as $imp | $own | index($imp))
       | select(.design_refs | index($des))] | sort_by(.id)
    | select(length > 0 and (map(.id) | length == (unique|length)))
    | select(all(.[];
        (.changes | type == "array" and length > 0)
        and all(.changes[];
          (.path | type == "string" and (contains("\u0000")|not))
          and (if .kind == "EXACT_FILE" then
                 (.operation == "CREATE" or .operation == "MODIFY") and (.path|canonical_path)
               elif .kind == "NEW_FILE_ROOT" then
                 .operation == "CREATE" and (.path|sub("/$";"")|canonical_path)
               else false end))))' "$CONTRACT_FILE")" || return 1
  changes="$(jq -c '[.[].changes[] | {kind,path:(if .kind=="NEW_FILE_ROOT" then .path|sub("/$";"") else .path end)}]
    | unique | .[]' <<< "$records")" || return 1
  [ -n "$changes" ] || return 1

  digest="$(
    {
      printf '%s\0%s\0%s\0%s\0' unit-handoff-source-v1 "$source" "$des" "$records"
      while IFS= read -r change; do
        kind="$(jq -er '.kind' <<< "$change")" || return 1
        IFS= read -r -d '' path < <(jq -j '.path,"\u0000"' <<< "$change") || return 1
        # Literal pathspec, exact entry, mode/type/OID. A root entry is a
        # Git tree OID and therefore binds all descendant names/modes/blobs.
        # A missing path is not evidence of implementation.
        entry="$(git --literal-pathspecs ls-tree --full-tree "$tree" -- "$path")" || return 1
        [[ "$entry" == *$'\t'* && "$entry" != *$'\n'* ]] || return 1
        meta="${entry%%$'\t'*}"
        read -r mode type oid <<< "$meta"
        [[ "$oid" =~ ^([0-9a-f]{40}|[0-9a-f]{64})$ ]] || return 1
        case "$kind:$mode:$type" in
          EXACT_FILE:100644:blob|EXACT_FILE:100755:blob|EXACT_FILE:120000:blob|NEW_FILE_ROOT:040000:tree) ;;
          *) return 1 ;;
        esac
        [ "$(git cat-file -t "$oid" 2>/dev/null)" = "$type" ] || return 1
        printf '%s\0%s\0%s\0%s\0%s\0' "$kind" "$path" "$mode" "$type" "$oid"
      done <<< "$changes"
    } | sha256_stdin
  )" || return 1
  [[ "$digest" =~ ^[0-9a-f]{64}$ ]] || return 1
  printf '%s\n' "$digest"
)
