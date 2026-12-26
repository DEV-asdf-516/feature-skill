#!/usr/bin/env python3
"""Replay immutable archived Git trees against two versions of the scope checks.

Run from the feature-skill checkout. --baseline must name trusted code because
the benchmark sources its runtime, scope and review libraries. The measured
interval includes Bash startup but excludes tree creation and all model calls.
"""
import argparse
from collections import Counter
from datetime import datetime
import json
from pathlib import Path
import re
from statistics import median
import subprocess
from tempfile import TemporaryDirectory
from time import perf_counter

if __package__:
    from .feature_runs import read, roots, stamp
else:
    from feature_runs import read, roots, stamp

CHECKOUT = Path(__file__).resolve().parents[1]
LIB = Path('.claude/skills/feature/scripts/lib')
REPLAY = """
set -eu -o pipefail
unset SCOPE_MANIFEST_OVERRIDE
WORK_DIR="$2"
source "$1/runtime.sh"
source "$1/contract/scope.sh"
source "$1/contract/review.sh"
TREE="$4"
snapshot_worktree_tree() { printf '%s' "$TREE"; }
case "$5" in
    fingerprint) compute_feature_fingerprint ;;
    violations) feature_scope_violations "$3" "$4" "$3" ;;
esac
"""


def freeze_sources(revision, dest):
    commit = subprocess.check_output(
        ['git', 'rev-parse', '--verify', '--end-of-options', revision + '^{commit}'],
        cwd=CHECKOUT, text=True).strip()
    for variant in ('before', 'after'):
        (dest / variant / 'contract').mkdir(parents=True)
    for file in ('runtime.sh', 'contract/scope.sh', 'contract/review.sh'):
        (dest / 'before' / file).write_bytes(subprocess.check_output(
            ['git', 'show', f'{commit}:{LIB}/{file}'], cwd=CHECKOUT))
        (dest / 'after' / file).write_bytes((CHECKOUT / LIB / file).read_bytes())
    return commit


def compare(libs, repo, work, trees, check, repeats):
    samples = [[], []]
    expected = None
    for turn in range(repeats):
        for i in ((0, 1) if turn % 2 == 0 else (1, 0)):
            command = ['bash', '-c', REPLAY, '_', libs[i], work, *trees, check]
            t0 = perf_counter()
            run = subprocess.run(command, cwd=repo, capture_output=True, check=True)
            samples[i].append(perf_counter() - t0)
            if run.stderr:
                raise ValueError(f'{check} emitted diagnostics in {work}')
            result = run.stdout
            if expected is not None and result != expected:
                raise ValueError(f'{check} output changed in {work}')
            expected = result
    before, after = map(median, samples)
    return dict(before_s=before, after_s=after, speedup=before / after)


def aggregate(rows, check):
    before, after = (sum(row[check][k] for row in rows) for k in ('before_s', 'after_s'))
    return dict(before_s=before, after_s=after, speedup=before / after if after else None)


def replay(args, dest):
    commit = freeze_sources(args.baseline, dest)
    libs = dest / 'before', dest / 'after'
    rows, seen, skipped = [], set(), Counter()
    for root in roots(args.base.resolve()):
        repo = root.parent
        for archive in sorted(root.glob('archive/worktree/*/*/finalize.json')):
            data = read(archive)
            at = stamp(data.get('updated_at') or data.get('finalized_at'), args.start.tzinfo)
            if not at or not args.start.timestamp() <= at < args.end.timestamp():
                continue
            work = archive.parent / 'agent-work'
            trees = data.get('base_tree'), data.get('feature_tree')
            # Group linked worktrees by their recorded main checkout. Never
            # use a path from archive metadata as the command's cwd.
            main = Path(data.get('main_root') or data.get('source_root') or repo)
            if not (work / 'feature-scope.json').is_file():
                skipped['missing_scope'] += 1
                continue
            if (main, trees) in seen:
                skipped['duplicate_tree_pair'] += 1
                continue
            if not all(re.fullmatch(r'[0-9a-f]{40}(?:[0-9a-f]{24})?', t or '') and
                       subprocess.run(['git', 'cat-file', '-e', t + '^{tree}'],
                                      cwd=repo, stderr=subprocess.DEVNULL).returncode == 0
                       for t in trees):
                skipped['missing_tree'] += 1
                continue
            seen.add((main, trees))
            changes = subprocess.check_output(
                ['git', 'diff', '--no-renames', '--name-only', '-z', *trees, '--'], cwd=repo)
            row = dict(repo=main.name, feature=data.get('feature'), files_changed=changes.count(b'\0'))
            for check in ('fingerprint', 'violations'):
                row[check] = compare(libs, repo, work, trees, check, args.repeats)
            rows.append(row)
    return dict(baseline=commit, repeats=args.repeats, pairs=len(rows), skipped=skipped,
                fingerprint=aggregate(rows, 'fingerprint'), violations=aggregate(rows, 'violations'),
                rows=rows)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('base', type=Path)
    parser.add_argument('--baseline', required=True)
    parser.add_argument('--start', required=True, type=datetime.fromisoformat)
    parser.add_argument('--end', required=True, type=datetime.fromisoformat)
    parser.add_argument('--repeats', type=int, default=3)
    options = parser.parse_args()
    if options.repeats < 1 or not options.start.tzinfo or not options.end.tzinfo or options.start >= options.end:
        parser.error('Use positive repeats and an increasing date range with explicit UTC offsets.')
    with TemporaryDirectory() as directory:
        print(json.dumps(replay(options, Path(directory)), indent=2))
