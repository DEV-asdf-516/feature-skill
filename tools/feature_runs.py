#!/usr/bin/env python3
"""Read-only timings for Claude-led feature runs. No model calls or transcript text output."""
import argparse
from collections import Counter, defaultdict
from datetime import datetime
import json
import os
from pathlib import Path
import re
from statistics import median

SKIP = {'.git', 'node_modules', 'target', 'vendor', '.venv', 'venv', '.gradle', '.build'}
FINALIZE = re.compile(r"""(?:feature-run\.sh|feature-skill["']?\s+run)["']?\s+([^\n;&|]+)""")


def stamp(value, tz):
    if not value:
        return None
    dt = datetime.fromisoformat(value.replace('Z', '+00:00'))
    return (dt if dt.tzinfo else dt.replace(tzinfo=tz)).timestamp()


def records(path):
    if path.is_file():
        with path.open('rb') as stream:
            for line in stream:
                if line.strip():
                    row = json.loads(line)
                    if isinstance(row, dict):
                        yield row


def read(path):
    return json.loads(path.read_bytes()) if path.is_file() else {}


def roots(base):
    for directory, dirs, files in os.walk(base):
        if '.agent-work' in dirs and '.git' in dirs + files:
            yield Path(directory) / '.agent-work'
        dirs[:] = sorted(d for d in dirs if d not in SKIP and d != '.agent-work')


def candidates(root):
    yield root
    for pattern in ('archive/worktree/*/*/agent-work', 'archive/manual/*/agent-work',
                    'archive/*', 'archive/*/worktree-agent-work'):
        yield from root.glob(pattern)


def inventory(workdirs, start, end):
    """One bootstrap can have several finalize attempts or copied worktree archives."""
    runs = defaultdict(list)
    tz = start.tzinfo
    for root in workdirs:
        for directory in candidates(root):
            meta = read(directory / 'feature.json')
            if not meta.get('created_at') or not meta.get('feature'):
                continue
            state = read(directory / 'run-state.json')
            final = read(directory.parent / 'finalize.json') if directory != root else {}
            created = stamp(meta['created_at'], tz)
            updated = stamp(final.get('updated_at') or final.get('finalized_at')
                            or state.get('updated_at'), tz) or created
            if updated < start.timestamp() or created >= end.timestamp():
                continue
            key = (meta.get('main_root') or meta['source_root'], meta['feature'], created)
            runs[key].append((updated, directory, state, final))
    return runs


def claude_index(projects, sessions, tz):
    """Collect only runner command times and explicit parent question waits."""
    commands = defaultdict(list)
    waits = defaultdict(list)
    for path in projects.glob('*/*.jsonl'):
        sid = path.stem
        if sid not in sessions:
            continue
        questions = {}
        for row in records(path):
            if row.get('sessionId') != sid or row.get('isSidechain'):
                continue
            at = stamp(row.get('timestamp'), tz)
            msg = row.get('message')
            parts = msg.get('content') if isinstance(msg, dict) else None
            if at is None or not isinstance(parts, list):
                continue
            for b in parts:
                if not isinstance(b, dict):
                    continue
                if b.get('type') == 'tool_result':
                    asked = questions.pop(b.get('tool_use_id'), None)
                    if asked is not None and asked < at:
                        waits[sid].append((asked, at))
                if b.get('type') != 'tool_use' or row.get('type') != 'assistant':
                    continue
                if b.get('name') == 'AskUserQuestion' and b.get('id'):
                    questions[b['id']] = at
                if b.get('name') == 'Bash':
                    cmd = (b.get('input') or {}).get('command', '')
                    for match in FINALIZE.finditer(cmd or ''):
                        args = match[1]
                        feature = re.search(r"""(?:^|\s)--feature(?:\s+|=)['"]?([\w.-]+)""", args)
                        if feature and re.search(r'(?:^|\s)--finalize(?:\s|$)', args):
                            commands[sid, feature[1]].append(at)
    return commands, waits


def partition(history, requests, waits, start, stop, tz):
    """Partition wall time. Native execution takes precedence over parent inactivity."""
    events = [(stamp(e['at'], tz), e) for e in history if e.get('at')]
    events.sort(key=lambda pair: pair[0])
    spans = []
    for req in requests:
        # Foreground Agent may finish before PostToolUse. An actual result
        # together with its recorded dispatch attempt bounds this case.
        right = stamp(req.get('result_ready_at'), tz)
        left = stamp(req.get('dispatched_at'), tz)
        if left is None and right and req.get('state') == 'CONSUMED':
            left = stamp((req.get('dispatch_attempt') or {}).get('at'), tz)
        if left and right and right >= left:
            spans.append((left, right, 'native_' + req['role'].lower()))
    points = {start, stop}
    for t in [t for t, _ in events] + [t for span in spans + waits for t in span[:2]]:
        if start < t < stop:
            points.add(t)
    totals = Counter()
    i, current = 0, {}
    points = sorted(points)
    for a, b in zip(points, points[1:]):
        while i < len(events) and events[i][0] <= a:
            current = events[i][1]
            i += 1
        status = current.get('status', 'unknown')
        native = next((name for left, right, name in spans if left <= a < right), None)
        if native:
            group = native
        elif status == 'RUNNING':
            group = 'runner_' + current['stage']
        elif any(left <= a < right for left, right in waits):
            group = 'question'
        else:
            group = status.lower()
        totals[group] += b - a
    return {k: round(v, 3) for k, v in totals.items()}


def evidence(attempts, tz):
    updated, directory, state, final = max(attempts, key=lambda a: (a[0], a[3].get('status') == 'FINALIZED'))
    requests = [read(p) for p in sorted((directory / 'native-agent/requests').glob('*.json'))]
    parents = {req.get('owner_session_id') for req in requests}
    parents.update(r.get('session_id') for r in records(directory / 'parent-sessions.jsonl'))
    usage = {row['invocation_id']: row for row in records(directory / 'usage.jsonl')
             if row.get('invocation_id')}
    parents.update(r.get('parent_session_id') for r in usage.values())
    return updated, directory, state, final, requests, parents - {None, ''}, usage


def repeat_counts(rows, *, fast=False):
    """Report observed repetition, never infer a reusable pass from a command alone."""
    commands, snapshots, passed = set(), set(), set()
    counts = Counter(runs=len(rows), missing_command=0, repeated_command=0, missing_tree=0,
                     repeated_snapshot=0, after_snapshot_pass=0)
    for row in rows:
        command = row.get('cmd_sha256') if fast else row.get('argv')
        tree = row.get('tree_before') if fast else row.get('tree')
        known_command = (isinstance(command, str) and bool(command)) if fast else (
            isinstance(command, list) and bool(command) and all(isinstance(x, str) for x in command))
        known_tree = isinstance(tree, str) and bool(tree)
        counts['missing_tree'] += not known_tree
        if not known_command:
            counts['missing_command'] += 1
            continue
        key = command if fast else tuple(command)
        counts['repeated_command'] += key in commands
        commands.add(key)
        if not known_tree:
            continue
        fingerprint = (key, tree)
        counts['repeated_snapshot'] += fingerprint in snapshots
        counts['after_snapshot_pass'] += fingerprint in passed
        snapshots.add(fingerprint)
        if row.get('status') == 'PASS':
            passed.add(fingerprint)
    return dict(counts)


def verification_work(rows):
    """Tree matches alone cannot establish identical external dependencies or commands."""
    seen, passed = set(), set()
    work = Counter(runs=len(rows), duration_s=0, missing_duration=0, missing_tree=0,
                   repeated_tree=0, repeated_tree_s=0, after_pass=0, after_pass_s=0, nonpass_s=0)
    for row in rows:
        duration = row.get('duration_sec')
        if type(duration) not in (int, float) or duration < 0:
            work['missing_duration'] += 1
            duration = 0
        work['duration_s'] += duration
        if row.get('status') != 'PASS':
            work['nonpass_s'] += duration
        tree = row.get('tree')
        if not isinstance(tree, str) or not tree:
            work['missing_tree'] += 1
            continue
        if tree in seen:
            work.update(repeated_tree=1, repeated_tree_s=duration)
        if tree in passed:
            work.update(after_pass=1, after_pass_s=duration)
        if row.get('status') == 'PASS':
            passed.add(tree)
        seen.add(tree)
    return dict(work)


def summarize_run(key, attempts, data, bounds, index):
    repo, feature, created = key
    updated, directory, state, final, requests, parents, usage = data
    start, end = bounds
    tz = start.tzinfo
    commands, waits = index
    def in_window(at):
        return at is not None and start.timestamp() <= stamp(at, tz) < end.timestamp()

    history = [e for e in state.get('history', []) if e.get('at') and stamp(e['at'], tz) < end.timestamp()]
    runner_status = history[-1]['status'] if history else state.get('status')
    # A live checkout may have progressed since the requested cutoff. Never
    # attribute a later completion, check or invocation to the earlier window.
    snapshot = updated >= end.timestamp()
    if snapshot:
        final = {}
        updated = stamp(history[-1]['at'], tz) if history else created
        runner_status = history[-1]['status'] if history else 'UNKNOWN'
    last_done = max((stamp(e['at'], tz) for e in history if e.get('status') == 'DONE'), default=None)
    finished = stamp(final.get('finalized_at'), tz)
    status = final.get('status') or runner_status or 'UNKNOWN'
    wall_end = finished or updated
    complete = start.timestamp() <= created and wall_end < end.timestamp()
    if not complete:
        status = 'CENSORED'
    finish_cmds = [t for sid in parents for t in commands[sid, feature]
                   if last_done and finished and last_done <= t < finished]
    measured = finished - max(finish_cmds) if finish_cmds else None
    times = partition(history, requests, [gap for sid in parents for gap in waits[sid]],
                      max(created, start.timestamp()), min(wall_end, end.timestamp()), tz)
    core = sum(t for k, t in times.items() if k.startswith(('native_', 'runner_'))
               and k != 'native_agent_required')
    report = {} if snapshot else read(directory / 'post-run-report.json').get('verification_summary', {})
    checks = report.get('feature', {})
    tests = [row for p in directory.glob('units/*/targeted-test.history.jsonl')
             for row in records(p) if in_window(row.get('at'))]
    verify = [row for row in records(directory / 'reviews/verify.history.jsonl') if in_window(row.get('at'))]
    tests.sort(key=lambda r: stamp(r['at'], tz))
    fast = [row for row in records(directory / 'fast-check/history.jsonl')
            if in_window(row.get('finished_at') or row.get('at'))]
    usage = {k: r for k, r in usage.items() if in_window(r.get('recorded_at'))}
    native = [r for r in usage.values() if r.get('cli') == 'claude_native']
    codex = [r for r in usage.values() if r.get('cli') == 'codex']
    conflicts = {a[3].get('updated_at') for a in attempts
                 if a[3].get('status') == 'CONFLICT' and in_window(a[3].get('updated_at'))}
    files = None
    patch = directory.parent / 'feature.patch'
    if not snapshot and patch.is_file():
        with patch.open('rb') as stream:
            files = sum(line.startswith(b'diff --git ') for line in stream)
    archived = stamp(read(directory.parent / 'manifest.json').get('archived_at'), tz) if finished else None
    return dict(repo=Path(repo).name, feature=feature, created=datetime.fromtimestamp(created, tz).isoformat(),
                status=status, runner_status=runner_status, copies=len(attempts), conflicts=len(conflicts),
                wall_s=round(sum(times.values()), 3), core_s=round(core, 3), phases_s=times,
                finalize_command_s=round(measured, 3) if measured is not None else None,
                archive_tail_s=round(finished - archived) if archived else None,
                merge_verified=(final.get('merge_verification') or {}).get('status'),
                native_calls=len(native), native_missing=sum(r.get('input_uncached') is None for r in native),
                codex_calls=len(codex), codex_observed_tokens=sum(r.get('tokens_total') or 0 for r in codex),
                codex_missing=sum(r.get('tokens_total') is None for r in codex),
                units=report.get('unit', {}).get('units'), patch_files=files,
                check_s=sum(t['duration_sec'] for t in tests + verify if t.get('duration_sec') is not None),
                verification_work=verification_work(verify),
                targeted_repetition=repeat_counts(tests), fast_repetition=repeat_counts(fast, fast=True),
                targeted=len(tests), targeted_fail=sum(t.get('status') != 'PASS' for t in tests),
                verify=len(verify), verify_fail=sum(t.get('status') != 'PASS' for t in verify),
                reviews=checks.get('review', {}).get('reviewer_outputs'),
                changes=checks.get('review', {}).get('request_changes'),
                issues=checks.get('review', {}).get('issues'),
                stops=Counter(e.get('reason') or 'unknown' for e in history
                              if e.get('status') == 'NEED_USER' and in_window(e.get('at'))))


def summary(rows):
    done = [r for r in rows if r['status'] == 'FINALIZED']

    def med(field):
        values = [r[field] for r in done if r[field] is not None]
        return round(median(values), 2) if values else None

    def totals(field):
        counts = Counter()
        for row in done:
            counts.update(row[field])
        return dict(counts)

    return dict(runs=len(rows), archived_copies=sum(r['copies'] for r in rows),
                finalized=len(done), statuses=Counter(r['status'] for r in rows),
                wall_s=med('wall_s'), core_s=med('core_s'), units=med('units'), patch_files=med('patch_files'),
                codex_observed_tokens=sum(r['codex_observed_tokens'] for r in rows),
                codex_missing=sum(r['codex_missing'] for r in rows),
                native_missing=sum(r['native_missing'] for r in rows),
                finalized_totals={k: sum(r[k] for r in done if r[k] is not None)
                                  for k in ('core_s', 'units', 'targeted', 'targeted_fail', 'verify',
                                            'verify_fail', 'reviews', 'changes', 'issues')},
                targeted_repetition=totals('targeted_repetition'), fast_repetition=totals('fast_repetition'),
                verification_work=totals('verification_work'),
                finalized_with_command=sum(r['finalize_command_s'] is not None for r in done),
                finalize_command_s=med('finalize_command_s'), archive_tail_s=med('archive_tail_s'),
                finalized_with_changes=sum((r['changes'] or 0) > 0 for r in done),
                finalized_with_check_failure=sum(r['targeted_fail'] + r['verify_fail'] > 0 for r in done),
                finalized_phases_s=sum((Counter(r['phases_s']) for r in done), Counter()),
                check_s=sum(r['check_s'] for r in done), stops=sum((Counter(r['stops']) for r in rows), Counter()))


def audit(base, projects, start, end):
    workdirs = list(roots(base))
    runs = inventory(workdirs, start, end)
    data = {key: evidence(attempts, start.tzinfo) for key, attempts in runs.items()}
    sessions = set().union(*(item[5] for item in data.values()))
    index = claude_index(projects, sessions, start.tzinfo)
    rows = [summarize_run(key, runs[key], data[key], (start, end), index) for key in sorted(runs)]
    repos = {r['repo'] for r in rows}
    return dict(start=start.isoformat(), end=end.isoformat(), workdirs=len(workdirs),
                total=summary(rows), by_repo={name: summary([r for r in rows if r['repo'] == name])
                                             for name in sorted(repos)}, runs=rows)


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('base', type=Path)
    parser.add_argument('--projects', type=Path, default=Path.home() / '.claude/projects')
    parser.add_argument('--start', required=True, type=datetime.fromisoformat)
    parser.add_argument('--end', required=True, type=datetime.fromisoformat)
    args = parser.parse_args()
    if not args.base.is_dir() or not args.projects.is_dir():
        parser.error('Expected a project root and a Claude projects directory.')
    if not args.start.tzinfo or not args.end.tzinfo or args.start >= args.end:
        parser.error('Use an increasing range with explicit UTC offsets.')
    print(json.dumps(audit(args.base.resolve(), args.projects, args.start, args.end), indent=2))
