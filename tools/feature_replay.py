#!/usr/bin/env python3
"""Offline context-cap replay for archived Claude native worker handoffs.

Keep observed sessions, outputs, unit order and input growth. A simulated fresh
agent replaces a resume only at a known unit transition. Drop the inherited
prefix until the next reset or a context shrink. This projects main-model token
volume, not latency, billed cost or quality. Logs and archives stay read-only.
The time window selects handoffs by recorded_at. Within a handoff, api_s
counts consecutive request-to-assistant and streaming intervals. tool_s counts
intervals ending in tool results. These elapsed intervals include waiting.
"""
import argparse
from collections import Counter, defaultdict
from datetime import datetime
import json
from pathlib import Path
import re
from statistics import median, quantiles

if __package__:
    from .feature_runs import evidence, inventory, records, roots, stamp
else:
    from feature_runs import evidence, inventory, records, roots, stamp

MARKER = re.compile(r'^FEATURE-NATIVE-REQUEST /[^\n]*/(native-[\w-]+)\.json\s*$', re.M)
INPUTS = ('input_tokens', 'cache_read_input_tokens', 'cache_creation_input_tokens')
FIELDS = INPUTS + ('output_tokens',)
CAPS = (150000, 200000, 250000, 300000, 400000)


def checked_path(projects, row):
    """Never trust a log path supplied by a checkout outside Claude's projects tree."""
    if not isinstance(row.get('raw_log'), str) or not row['raw_log']:
        return None
    try:
        path = Path(row['raw_log']).resolve()
    except (OSError, ValueError, RuntimeError):
        return None
    if not path.is_relative_to(projects):
        return None
    parts = path.relative_to(projects).parts
    if (len(parts) != 4 or parts[1] != row.get('parent_session_id')
            or parts[2] != 'subagents' or parts[3] != f"agent-{row.get('agent_id')}.jsonl"):
        return None
    return path if path.is_file() else None


def requests(base, projects, start, end, coverage):
    logs = defaultdict(dict)
    seen = set()
    for (repo, _, _), attempts in inventory(roots(base), start, end).items():
        _, directory, _, _, _, _, usage = evidence(attempts, start.tzinfo)
        for rid, row in usage.items():
            if row.get('cli') != 'claude_native' or row.get('role') != 'WORKER' or rid in seen:
                continue
            seen.add(rid)
            at = stamp(row.get('recorded_at'), start.tzinfo)
            if at is None or not start.timestamp() <= at < end.timestamp():
                coverage['outside_or_undated'] += 1
                continue
            coverage['worker_handoffs'] += 1
            path = checked_path(projects, row)
            if not path or row.get('request_id') != rid:
                coverage['missing_or_untrusted'] += 1
                continue
            unit, label = row.get('unit_id'), row.get('label') or ''
            if not unit and re.fullmatch(r'[\w.-]+', label):
                # Older usage lacks unit_id. Require one unambiguous log in the archive.
                matches = list(directory.glob(f'units/*/{label}.log'))
                if len(matches) == 1:
                    unit = matches[0].parent.name
            logs[path][rid] = (Path(repo).name, unit, label.startswith('worker-'))
    return logs


def valid(part):
    return isinstance(part, dict) and all(type(part.get(k)) is int and part[k] >= 0 for k in FIELDS)


def decode(messages, coverage):
    """Top-level usage counts main messages once. Only individual message
    iterations represent actual context sizes. Advisor calls are separate."""
    totals, contexts = Counter(), []
    for usage in messages.values():
        if not valid(usage):
            return None
        parts = usage.get('iterations') or [dict(usage, type='message')]
        if not isinstance(parts, list) or not all(valid(p) for p in parts):
            return None
        main = [p for p in parts if p.get('type') == 'message']
        if not main or any(sum(p[k] for p in main) != usage[k] for k in FIELDS):
            return None
        contexts.extend(sum(p[k] for k in INPUTS) for p in main)
        for p in parts:
            if p.get('type') == 'advisor_message':
                totals['advisor_tokens'] += sum(p[k] for k in FIELDS)
            elif p.get('type') != 'message':
                coverage['unknown_iterations'] += 1
        totals['tokens'] += sum(usage[k] for k in FIELDS)
        totals['cache_reads'] += usage['cache_read_input_tokens']
    if contexts:
        totals.update(handoffs=1, requests=len(messages), main_iterations=len(contexts))
        return totals, contexts


def transcript(path, expected, tz, coverage):
    """Bound each handoff by consecutive dispatch markers, never across a missing one."""
    segments = {}
    rid, prev = None, None
    for row in records(path):
        kind, msg = row.get('type'), row.get('message') or {}
        if not isinstance(msg, dict):
            raise ValueError('Invalid transcript message')
        content = msg.get('content')
        if kind == 'user' and isinstance(content, str):
            marker = MARKER.search(content)
            if not marker:
                continue
            rid = marker[1]
            if rid not in expected:
                segments[rid] = None
                continue
            if rid in segments:
                segments[rid] = None
                continue
            segments[rid] = ({}, Counter())
            prev = None
        elif kind not in ('assistant', 'user', 'api-request'):
            continue
        elif kind == 'user':
            if not isinstance(content, list) or not any(
                isinstance(b, dict) and b.get('type') == 'tool_result' for b in content
            ):
                continue
            kind = 'tool_result'
        if not segments.get(rid):
            continue
        if (row.get('sessionId') not in (None, path.parent.parent.name)
                or row.get('agentId') not in (None, path.stem.removeprefix('agent-'))):
            coverage['foreign_rows'] += 1
            continue
        messages, timing = segments[rid]
        mid = msg.get('id')
        if kind == 'assistant' and not row.get('isApiErrorMessage') and msg.get('model') != '<synthetic>':
            if not isinstance(mid, str) or not mid:
                segments[rid] = None
                continue
            messages[mid] = msg.get('usage')  # last streaming fragment
        at = stamp(row.get('timestamp'), tz)
        if at is None:
            continue
        if prev:
            left, prior, last_mid = prev
            bucket = 'other_s'
            if kind == 'assistant' and (prior == 'api-request' or prior == 'assistant' and last_mid == mid):
                bucket = 'api_s'
            elif kind == 'tool_result':
                bucket = 'tool_s'
            timing[bucket] += max(0, at - left)
            at = max(at, left)
        prev = at, kind, mid
    coverage['unmatched'] += len(expected.keys() - segments.keys())
    chain = []
    for rid, entry in segments.items():
        result = decode(entry[0], coverage) if entry else None
        if not result:
            if rid in expected:
                coverage['incomplete'] += 1
            if chain:
                yield chain
                chain = []
            continue
        totals, contexts = result
        totals.update(entry[1])
        repo, unit, implements = expected[rid]
        if not unit:
            coverage['unidentified_unit'] += 1
        if chain and repo != chain[-1][0]:
            yield chain
            chain = []
        chain.append((repo, unit, implements, totals, contexts))
    if chain:
        yield chain


def simulate(chains, baseline, cap, fresh, extra_input=0, extra_calls=0):
    """Extra discovery context persists. Model its extra calls at half that growth."""
    savings = resets = eligible = 0
    for chain in chains:
        previous, peak, drop = None, 0, 0
        for _, unit, implements, _, contexts in chain:
            if previous and unit and unit != previous and implements:
                eligible += 1
                if peak >= cap:
                    resets += 1
                    drop = max(0, contexts[0] - fresh - extra_input)
                    savings -= extra_calls * (fresh + extra_input // 2)
                    peak = 0
            for size in contexts:
                if size <= drop:  # a compacted context cannot retain the old prefix
                    drop = 0
                peak = max(peak, size - drop)
                savings += drop
            previous = unit
    return dict(cap=cap, eligible=eligible, additional_rotations=resets,
                hypothetical_extra_calls=resets * extra_calls, projected_saved_tokens=savings,
                projected_saved_pct=round(100 * savings / baseline, 2) if baseline else None)


def summary(chains, scenarios, caps=CAPS):
    total = Counter()
    for chain in chains:
        for _, _, _, stats, _ in chain:
            total.update(stats)
    return dict(chains=len(chains), observed={k: round(v, 3) for k, v in total.items()},
                replay={key: [simulate(chains, total['tokens'], cap, **args) for cap in caps]
                        for key, args in scenarios.items()})


def audit(base, projects, start, end, caps=CAPS):
    coverage, by_repo = Counter(), defaultdict(list)
    logs = requests(base, projects.resolve(), start, end, coverage)
    for path, expected in logs.items():
        try:
            chains = list(transcript(path, expected, start.tzinfo, coverage))
        except (OSError, ValueError):
            coverage['unreadable_handoffs'] += len(expected)
            continue
        for chain in chains:
            by_repo[chain[0][0]].append(chain)
    all_chains = [c for group in by_repo.values() for c in group]
    fresh = [c[0][-1][0] for c in all_chains]
    scenarios = {}
    if fresh:
        p90 = int(quantiles(fresh, n=10)[-1]) if len(fresh) > 1 else fresh[0]
        scenarios = dict(median=dict(fresh=int(median(fresh))),
                         rediscovery=dict(fresh=p90, extra_input=20000, extra_calls=2),
                         stress=dict(fresh=p90, extra_input=50000, extra_calls=4))
    return dict(start=start.isoformat(), end=end.isoformat(), coverage=coverage,
                scenarios=scenarios, total=summary(all_chains, scenarios, caps),
                by_repo={name: summary(group, scenarios, caps) for name, group in sorted(by_repo.items())})


if __name__ == '__main__':
    parser = argparse.ArgumentParser(description=__doc__)
    parser.add_argument('base', type=Path)
    parser.add_argument('--projects', type=Path, default=Path.home() / '.claude/projects')
    parser.add_argument('--start', required=True, type=datetime.fromisoformat)
    parser.add_argument('--end', required=True, type=datetime.fromisoformat)
    parser.add_argument('--cap', type=int, action='append', help='Context threshold in tokens. Repeat for comparison.')
    args = parser.parse_args()
    if args.cap and min(args.cap) <= 0:
        parser.error('Use positive context thresholds.')
    caps = sorted(set(args.cap or CAPS))
    if not args.start.tzinfo or not args.end.tzinfo or args.start >= args.end:
        parser.error('Use an increasing range with explicit UTC offsets.')
    print(json.dumps(audit(args.base.resolve(), args.projects, args.start, args.end, caps), indent=2))
