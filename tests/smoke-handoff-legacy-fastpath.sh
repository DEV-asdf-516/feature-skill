#!/usr/bin/env bash
# Differential proof for the legacy/no-handoff positive fast path. The original
# ordered reader is the reference; production graph/checkpoint code is unchanged.
# No model or network. Count jq launches, not timings.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
LIB="$ROOT/.claude/skills/feature/scripts/lib/contract"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/handoff-legacy-fastpath-XXXXXX")"
trap 'rm -rf -- "$TMP"' EXIT
WORK_DIR="$TMP/state with spaces"
CONTRACT_FILE="$TMP/contract.json"
TRACE="$TMP/jq.calls"
INCOMING_CALLS="$TMP/incoming.calls"
export LC_ALL=C
mkdir -p "$WORK_DIR/units"
source "$LIB/scope.sh"
source "$LIB/handoff.sh"
sha256_stdin() {
  if command -v sha256sum >/dev/null 2>&1; then sha256sum | awk '{print $1}'; else shasum -a 256 | awk '{print $1}'; fi
}
jq() { printf '%s\n' jq >> "$TRACE"; command jq "$@"; }
fail() { printf '[SMOKE FAIL] %s\n' "$*" >&2; exit 1; }

# Exact old readers, including the early exit on the first nonempty metadata.
legacy_normalize_rows() (
  set -o pipefail
  local rows row hash
  rows="$(jq -ceS "$HANDOFF_RECOVERY_ROWS_JQ"'select(handoff_rows) | sort_by(.key)' <<< "$1")" || return 1
  while IFS= read -r row; do
    [ -n "$row" ] || continue
    hash="$(jq -Sc '{source_unit,design_ref,implementation_ref,reason,source_fingerprint}' <<< "$row" | sha256_stdin)" || return 1
    jq -e --arg hash "$hash" '.key==(.source_unit+":"+ .design_ref+":"+ .implementation_ref+":"+ $hash)' <<< "$row" >/dev/null || return 1
  done < <(jq -c '.[]' <<< "$rows")
  printf '%s\n' "$rows"
)
legacy_recovery_context() {
  local f rc incoming
  for f in "$WORK_DIR"/units/*/done.json; do
    [ -e "$f" ] || [ -L "$f" ] || continue
    rc=0
    jq -es 'length == 1 and (.[0] | type=="object")' "$f" >/dev/null || return 1
    jq -e '(. as $r | all(["handoffs","incoming_handoffs","completed_handoffs"][]; . as $k | ($r|has($k)|not) or ($r[$k]|type=="array")))' "$f" >/dev/null || return 1
    jq -e '((.handoffs//[])|length)+((.incoming_handoffs//[])|length)+((.completed_handoffs//[])|length)>0' "$f" >/dev/null || rc=$?
    case "$rc" in
      0) incoming="$(unit_incoming_handoffs "$1")" || return 1
         legacy_normalize_rows "$incoming"; return;;
      1) ;;
      *) return 1;;
    esac
  done
  printf '[]\n'
}
legacy_handoffs_settled() {
  local rows target targets
  rows="$(unit_handoff_rows)" || return 1
  [ -n "$rows" ] || return 0
  targets="$(jq -sr --slurpfile c "$CONTRACT_FILE" '
    [.[] | .implementation_ref as $imp | $c[0].units[] | select(.implementation_refs | index($imp)) | .id] | unique[]' <<< "$rows")" || return 1
  while IFS= read -r target; do unit_done_valid "$target" || return 1; done <<< "$targets"
}

# Fixed graph resolver boundary for an exact comparison of dispatch/early
# return, independent of a full project. Settled uses real unit_handoff_rows,
# actual route/shape checking and source-key generation; intrinsic completion
# and source byte evidence are mocked here (covered by their own real-Git
# smoke suites), so graph-bearing targets can be forced valid/invalid.
IDS='01-unit 02-unit 03-unit'
IDS_RC=0
TARGET_INVALID=''
INCOMING_RC=0
unit_ids() { printf '%s\n' $IDS; return "$IDS_RC"; }
unit_done_contract_valid() { return 0; }
unit_done_valid() { [ "$1" != "$TARGET_INVALID" ]; }
unit_handoff_source_fingerprint() { printf '%064d\n' 5; }
decl='{"design_ref":"DES-001","implementation_ref":"IMP-002","reason":"Current receiving component"}'
row="$(command jq -c --arg fp "$(printf '%064d' 5)" '.+{source_unit:"01-unit",source_fingerprint:$fp}' <<< "$decl")"
key="$(command jq -Sc . <<< "$row" | sha256_stdin)"
INCOMING="$(command jq -c --arg key "01-unit:DES-001:IMP-002:$key" '[.+{key:$key}]' <<< "$row")"
unit_incoming_handoffs() { printf '%s\n' call >> "$INCOMING_CALLS"; printf '%s\n' "$INCOMING"; return "$INCOMING_RC"; }
cat > "$CONTRACT_FILE" <<'JSON'
{
  "units":[
    {"id":"01-unit","implementation_refs":["IMP-001"],"test_refs":["TST-001"]},
    {"id":"02-unit","implementation_refs":["IMP-002"],"test_refs":["TST-002"]},
    {"id":"03-unit","implementation_refs":["IMP-003"],"test_refs":["TST-003"]}
  ],
  "implementation":{
    "points":[{"id":"IMP-001","design_refs":["DES-001"]},{"id":"IMP-002","design_refs":["DES-001"]},{"id":"IMP-003","design_refs":["DES-003"]}],
    "tests":[{"id":"TST-002","implementation_refs":["IMP-002"],"acceptance_refs":["AC-001"]}]
  },
  "design":{"acceptance":[{"id":"AC-001","mode":"AUTOMATED","design_refs":["DES-001"]}]}
}
JSON

reset() {
  rm -rf -- "$WORK_DIR/units"
  mkdir -p "$WORK_DIR/units"
  IDS='01-unit 02-unit 03-unit'; IDS_RC=0; TARGET_INVALID=''; INCOMING_RC=0
}
put() { mkdir -p "$WORK_DIR/units/$1"; printf '%s' "$2" > "$WORK_DIR/units/$1/done.json"; }
graph() { put 01-unit "{\"handoffs\":[$decl]}"; }
capture() { # name, command...
  local label="$1" rc=0
  shift
  : > "$TRACE"; : > "$INCOMING_CALLS"
  "$@" > "$TMP/$label.out" 2> "$TMP/$label.err" || rc=$?
  printf '%s\n' "$rc" > "$TMP/$label.rc"
  cp "$INCOMING_CALLS" "$TMP/$label.dispatch"
  wc -l < "$TRACE" | tr -d ' ' > "$TMP/$label.jq"
}
compare() { # case, function kind, expected rc, expected dispatch count (context only)
  local case_name="$1" kind="$2" expected="$3" dispatch="${4:-0}"
  if [ "$kind" = context ]; then
    capture old legacy_recovery_context 03-unit
    capture new unit_handoff_recovery_context 03-unit
  else
    capture old legacy_handoffs_settled
    capture new unit_handoffs_settled
  fi
  cmp -s "$TMP/old.rc" "$TMP/new.rc" && cmp -s "$TMP/old.out" "$TMP/new.out" &&
    cmp -s "$TMP/old.dispatch" "$TMP/new.dispatch" || fail "$case_name/$kind differs from original"
  [ "$(cat "$TMP/new.rc")" = "$expected" ] || fail "$case_name/$kind expected rc $expected"
  [ "$(wc -l < "$TMP/new.dispatch" | tr -d ' ')" = "$dispatch" ] || fail "$case_name/$kind wrong graph dispatch"
}
both() { compare "$1" context "$2" "${4:-0}"; compare "$1" settled "$3"; }

reset; both absent 0 0
put 01-unit '{}'; put 02-unit '{"handoffs":[],"incoming_handoffs":[],"completed_handoffs":[]}'; both absent-or-empty 0 0
# Strict probe vs settled's historical no-outgoing behavior: null other
# metadata never becomes a positive proof, but the old settled reader
# ignores it on a record that makes no outgoing declaration.
reset; put 01-unit '{"incoming_handoffs":null}'; both bad-incoming 1 0
reset; put 01-unit '{"completed_handoffs":123}'; both bad-ack 1 0
for value in '{"handoffs":null}' '{"handoffs":"x"}' '{"handoffs":{}}' '{"handoffs":1}' null 42 '"x"' true '[]' '{} {}' '' '{"handoffs":['; do
  reset; put 01-unit "$value"; both "malformed:$value" 1 1
done
# Total row count alone is insufficient: two records in one file and an
# empty second file must not offset each other into a positive empty proof.
reset; put 01-unit '{} {}'; put 02-unit ''; both multidoc-offset-by-empty 1 1
reset; put 01-unit ''; put 02-unit '{} {}'; both empty-offset-by-multidoc 1 1
reset; printf '{}' > "$TMP/valid target"
mkdir -p "$WORK_DIR/units/01-unit" "$WORK_DIR/units/02-unit"
ln -s "$TMP/valid target" "$WORK_DIR/units/01-unit/done.json"
ln -s "$TMP/valid target" "$WORK_DIR/units/02-unit/done.json"
both valid-symlinks 0 0
reset; mkdir -p "$WORK_DIR/units/01-unit"; ln -s "$TMP/missing" "$WORK_DIR/units/01-unit/done.json"
both dangling-symlink 1 0
reset; mkdir -p "$WORK_DIR/units/01-unit/done.json"; both directory 1 0
# On systems where mode 000 really denies the current user, compare failure
# rather than accidentally treating an unreadable file as absent.
reset; put 01-unit '{}'; chmod 000 "$WORK_DIR/units/01-unit/done.json"
if [ ! -r "$WORK_DIR/units/01-unit/done.json" ]; then both unreadable 1 1; fi
chmod 600 "$WORK_DIR/units/01-unit/done.json"

# Nonempty graph must execute ordinary readers, preserving order and errors.
reset; graph; both graph-valid 0 0 1
TARGET_INVALID=02-unit; both graph-unsettled 0 1 1
TARGET_INVALID=''; INCOMING_RC=7; both graph-dispatch-error 1 0 1
reset; graph; put 03-unit '{"bad":'; both early-graph-before-malformed 0 1 1
reset; put 01-unit '{"bad":'; put 02-unit "{\"handoffs\":[$decl]}"; both malformed-before-graph 1 1
reset; graph; IDS_RC=7; both manifest-read-failure-fallback 0 0 1

# Same process and WORK_DIR, mutate records between calls: absence never cached.
reset; put 01-unit '{}'; both mutation-empty 0 0
graph; TARGET_INVALID=02-unit; both mutation-new-graph 0 1 1
TARGET_INVALID=''; put 01-unit '{"handoffs":'; both mutation-corrupt 1 1
put 01-unit '{}'; both mutation-restored 0 0

# Zero elements and positive proof under nounset; use an explicit count
# before any expansion of empty arrays, including Bash 3.2 compatibility.
reset
(
  set -u
  if [ "${BASH_VERSINFO[0]}" -ge 5 ]; then BASH_COMPAT=3.2; fi
  unit_handoff_graph_empty
  unit_handoff_graph_empty "$WORK_DIR/units/*/done.json"
  [ "$(unit_handoff_recovery_context 03-unit)" = '[]' ]
  unit_handoffs_settled
)
printf '[SMOKE PASS] legacy/empty/malformed/multidoc/link/directory/graph ordering and mutation cases equal reference under nounset\n'

# Deterministic subprocess-count evidence on a 20-unit valid legacy fixture.
reset; IDS=''
for ((i=1; i<=20; i++)); do
  id="$(printf '%02d-unit' "$i")"; IDS="$IDS $id"; put "$id" '{}'
done
compare count-context context 0
[ "$(cat "$TMP/old.jq")" = 60 ] && [ "$(cat "$TMP/new.jq")" = 1 ] || fail 'context subprocess reduction'
compare count-settled settled 0
[ "$(cat "$TMP/old.jq")" = 40 ] && [ "$(cat "$TMP/new.jq")" = 1 ] || fail 'settled subprocess reduction'
capture old legacy_normalize_rows '[]'; capture new unit_handoff_normalize_rows '[]'
cmp -s "$TMP/old.out" "$TMP/new.out" && cmp -s "$TMP/old.rc" "$TMP/new.rc" &&
  [ "$(cat "$TMP/old.jq")" = 2 ] && [ "$(cat "$TMP/new.jq")" = 0 ] || fail 'literal empty normalization reduction'
for value in ' [ ] ' null '{}' "$INCOMING"; do
  capture old legacy_normalize_rows "$value"; capture new unit_handoff_normalize_rows "$value"
  cmp -s "$TMP/old.out" "$TMP/new.out" && cmp -s "$TMP/old.rc" "$TMP/new.rc" || fail 'normalization semantics changed'
done
printf '[SMOKE PASS] N=20 legacy context jq 60→1, settled 40→1, literal [] normalization 2→0 (counts, not wall-time claims)\n'
