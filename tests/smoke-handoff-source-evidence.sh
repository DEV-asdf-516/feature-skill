#!/usr/bin/env bash
# Real git tree evidence; no runtime writes outside the temporary repo,
# network calls, or model calls.
set -euo pipefail
ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
source "$ROOT/.claude/skills/feature/scripts/lib/runtime.sh"
source "$ROOT/.claude/skills/feature/scripts/lib/contract/handoff-evidence.sh"
TMP="$(mktemp -d "${TMPDIR:-/tmp}/feature-handoff-source-XXXXXX")"
trap 'rm -rf -- "$TMP"' EXIT
cd "$TMP"
git init -q
mkdir -p src/own-root .agent-work/units/01-source
WORK_DIR="$TMP/.agent-work"
CONTRACT_FILE="$WORK_DIR/feature-contract.json"
DIR="$WORK_DIR/units/01-source"
printf 'own\n' > src/own.txt
printf 'root child\n' > src/own-root/child.txt
printf 'same literal path\n' > 'src/file [1].txt'
printf 'unrelated source\n' > src/sibling.txt
printf 'receiver\n' > src/receiver.txt
git add src
first_tree="$(git write-tree)"
# Standalone contract input: two IMPs owned by the source, only one realizes DES-001.
cat > "$CONTRACT_FILE" <<'JSON'
{
  "units": [
    {"id":"01-source","implementation_refs":["IMP-001","IMP-002"]},
    {"id":"02-receiver","implementation_refs":["IMP-003"]}
  ],
  "implementation": {"points": [
    {"id":"IMP-002","design_refs":["DES-002"],"behavior":"unrelated",
     "changes":[{"kind":"EXACT_FILE","path":"src/sibling.txt","operation":"MODIFY"}]},
    {"id":"IMP-003","design_refs":["DES-001"],"behavior":"receiver",
     "changes":[{"kind":"EXACT_FILE","path":"src/receiver.txt","operation":"MODIFY"}]},
    {"id":"IMP-001","design_refs":["DES-001"],"behavior":"source",
     "changes":[{"kind":"EXACT_FILE","path":"src/own.txt","operation":"MODIFY"},
                 {"kind":"NEW_FILE_ROOT","path":"src/own-root/","operation":"CREATE"},
                 {"kind":"EXACT_FILE","path":"src/file [1].txt","operation":"MODIFY"}]}
  ]}
}
JSON
cp "$CONTRACT_FILE" "$TMP/base.json"
completion() {
  jq -n --arg at "$2" '{version:2,unit_id:"01-source",worker_status:"DONE",targeted_test_status:"PASS",completed_at:$at}' > "$DIR/done.json"
  jq -n --arg tree "$1" --arg at "$2" '{version:1,unit_id:"01-source",completed_at:$at,tree:$tree}' > "$DIR/done-tree.json"
}
fingerprint() { unit_handoff_source_fingerprint 01-source DES-001; }
fail() { echo "[SMOKE FAIL] $*" >&2; exit 1; }
reject() { local out; if out="$(fingerprint 2>/dev/null)"; then fail "$* accepted"; fi; [ -z "$out" ] || fail "$* emitted a digest"; }
edit_contract() { jq "$1" "$TMP/base.json" > "$CONTRACT_FILE"; }
completion "$first_tree" first
base="$(fingerprint)"
[[ "$base" =~ ^[a-f0-9]{64}$ ]] || fail 'missing digest'
completion "$first_tree" retry
[ "$(fingerprint)" = "$base" ] || fail 'unrelated generation changed fingerprint'
printf 'unrelated source edited\n' >> src/sibling.txt
printf 'receiver edited\n' >> src/receiver.txt
git add src
unrelated_tree="$(git write-tree)"
[ "$unrelated_tree" != "$first_tree" ] || fail 'different tree not created'
completion "$unrelated_tree" unrelated
[ "$(fingerprint)" = "$base" ] || fail 'unrelated path changed fingerprint'
edit_contract '.implementation.points[0].behavior="new unrelated behavior" | .implementation.points |= reverse | walk(if type=="object" then to_entries|reverse|from_entries else . end)'
[ "$(fingerprint)" = "$base" ] || fail 'unrelated record or record ordering changed fingerprint'
edit_contract '.implementation.points[2].behavior="new source protocol behavior"'
[ "$(fingerprint)" != "$base" ] || fail 'source semantic contract unchanged'
cp "$TMP/base.json" "$CONTRACT_FILE"
printf 'new source code\n' >> src/own.txt
git add src/own.txt
[ "$(fingerprint)" = "$base" ] || fail 'live worktree/index used instead of completion tree'
completion "$(git write-tree)" changed
[ "$(fingerprint)" != "$base" ] || fail 'source blob unchanged'
git read-tree "$first_tree"
git update-index --chmod=+x src/own.txt
completion "$(git write-tree)" mode
[ "$(fingerprint)" != "$base" ] || fail 'source mode unchanged'
git read-tree "$first_tree"
printf 'root child edited\n' >> src/own-root/child.txt
git add src/own-root/child.txt
completion "$(git write-tree)" root
[ "$(fingerprint)" != "$base" ] || fail 'source root descendant unchanged'
completion "$first_tree" restore
[ "$(fingerprint)" = "$base" ] || fail 'same contract and evidence failed reuse'
echo '[SMOKE PASS] source fingerprint changes only for relevant IMP material and scoped Git objects'

# Missing, wrong, malformed, or unbound material is never a valid hash.
edit_contract '.implementation.points[2].changes[0].path="src/missing.txt"'
reject 'absent expected file'
edit_contract '.implementation.points[2].changes[0].path="src/own-root"'
reject 'directory used as file'
edit_contract '.implementation.points[2].changes[1].path="src/own.txt"'
reject 'blob used as root'
edit_contract '.implementation.points[2].design_refs=["DES-999"]'
reject 'no source-owned IMP for DES'
cp "$TMP/base.json" "$CONTRACT_FILE"
completion "$first_tree" valid
jq '.completed_at="older"' "$DIR/done-tree.json" > "$TMP/edit.json"; mv "$TMP/edit.json" "$DIR/done-tree.json"
reject 'stale completion tree'
completion "$first_tree" valid
jq '.unit_id="02-receiver"' "$DIR/done-tree.json" > "$TMP/edit.json"; mv "$TMP/edit.json" "$DIR/done-tree.json"
reject 'wrong completion tree unit'
completion "$first_tree" valid
jq '.unit_id="02-receiver"' "$DIR/done.json" > "$TMP/edit.json"; mv "$TMP/edit.json" "$DIR/done.json"
reject 'wrong done unit'
completion "$(printf '0%.0s' {1..40})" valid
reject 'missing git tree'
completion "$(git rev-parse "$first_tree:src/own.txt")" valid
reject 'blob instead of git tree'
completion "$first_tree" valid
printf '\n{}\n' >> "$DIR/done-tree.json"
reject 'additional tree witness'
completion "$first_tree" valid
rm "$DIR/done-tree.json"
reject 'missing tree witness'
completion "$first_tree" valid
mv "$DIR/done-tree.json" "$TMP/witness.json"
ln -s "$TMP/witness.json" "$DIR/done-tree.json"
reject 'symlinked tree witness'
echo '[SMOKE PASS] missing/stale/wrong/malformed source evidence fails closed'
