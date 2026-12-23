#!/usr/bin/env python3
"""워커와 러너의 명시적 smoke 선택자가 겹친 후보를 이미 있는 기록에서 센다(읽기 전용, 모델·테스트 실행 0회).

사용법: python3 tests/worker-overlap.py [--json] [--min N] <.agent-work 디렉터리>...
입력:   native-agent/requests/*.json(워커 요청) · units/<id>/unit.json(targeted_test) · units/<id>/targeted-test.history.jsonl(러너의 판정)
        usage.jsonl(비용) · ~/.claude/projects/*/*/subagents/agent-<id>.jsonl(워커가 실제로 부른 명령과 시각)
출력:   (규칙, 모델, 턴 종류, targeted 목록 크기)별 표와 피처별 재작업·경과 시간. native Agent 워커만 센다. 전사가 없는 턴은 '미관측'이다.
한계:   관찰 자료다. 과제가 다르므로 규칙의 효과를 증명하지 않는다. 같은 칸의 표본이 --min(기본 20) 턴보다 적으면 비교하지 않고 '미확인'으로 둔다.
"""
import collections
import datetime
import glob
import json
import os
import re
import shlex
import sys

TESTS = re.compile(r'run-smokes|smoke-|gradlew|\btest|vitest|jest|tsc|pytest|clippy|e2e|spec')
NEW_RULE = ('Default: when the code is written, return DONE', 'Default: fix it and return')


def when(text):
    return datetime.datetime.fromisoformat(text.replace('Z', '+00:00')).timestamp()


def lines(path):
    if not os.path.exists(path):
        return
    for raw in open(path, encoding='utf8', errors='replace'):
        try:
            yield json.loads(raw)
        except ValueError:
            continue


def runner_history(work, units):
    """Count readable records, keeping unknown totals separate from observed samples."""
    paths = {f'{work}/units/{unit}/targeted-test.history.jsonl' for unit in units}
    paths.update(os.path.join(os.path.dirname(p), 'targeted-test.history.jsonl')
                 for p in glob.glob(f'{work}/units/*/unit.json'))
    paths.update(glob.glob(f'{work}/units/*/targeted-test.history.jsonl'))
    observed, failures, issues = 0, 0, []
    for path in sorted(paths):
        def issue(reason, line=None):
            item = {'path': os.path.relpath(path, work), 'reason': reason}
            if line is not None:
                item['line'] = line
            issues.append(item)
        try:
            with open(path, 'rb') as stream:
                for n, raw in enumerate(stream, 1):
                    if not raw.strip():
                        continue
                    try:
                        record = json.loads(raw.decode('utf8'))
                    except UnicodeError:
                        issue('invalid_encoding', n)
                        continue
                    except ValueError:
                        issue('invalid_json', n)
                        continue
                    if not isinstance(record, dict) or record.get('status') not in ('PASS', 'FAIL', 'TIMEOUT', 'INCONCLUSIVE'):
                        issue('invalid_status_record', n)
                        continue
                    observed += 1
                    failures += record['status'] == 'FAIL'
        except FileNotFoundError:
            issue('missing')
        except OSError:
            issue('unreadable')
    complete = not issues
    return {'runner_tests': observed if complete else None, 'runner_failures': failures if complete else None,
            'runner_observed_tests': observed, 'runner_observed_failures': failures,
            'runner_history_complete': complete, 'runner_history_issues': issues}


def runner_history_text(feature):
    if feature['runner_history_complete']:
        return f"{feature['runner_tests']}({feature['runner_failures']})"
    reasons = ','.join(sorted({i['reason'] for i in feature['runner_history_issues']}))
    return f"미관측({reasons}; 관측분 {feature['runner_observed_tests']}건/실패 {feature['runner_observed_failures']}건)"


def selectors(argv):
    """명시적인 smoke 파일·사례만 비교한다. 축약·패턴·변수·프로필은 실행 계획 없이는 미확인이다."""
    args = list(argv)
    while args and (args[0] in {'bash', 'sh', 'zsh', 'command', 'env', 'time'} or re.fullmatch(r'[A-Za-z_]\w*=[^$`]*', args[0])):
        args.pop(0)
    if not args:
        return None
    script = os.path.normpath(args.pop(0))
    if script != 'tests/run-smokes.sh':
        if re.fullmatch(r'tests/smoke-[\w.-]+\.sh', script) and not args:
            return {(script, '')}
        return None
    if '--plan' in args:
        return set()
    if '--strict-selectors' not in args:
        return None
    out = set()
    while args:
        arg = args.pop(0)
        if arg == '--strict-selectors':
            continue
        if arg == '-j' and args and args[0].isdigit():
            args.pop(0)
            continue
        if re.fullmatch(r'-j[0-9]+', arg):
            continue
        # tests/run-smokes.sh uses one case selector, not a shell substring or stem.
        match = re.fullmatch(r'(?:\./)?(tests/smoke-[\w.-]+\.sh)(?::([\w.-]+))?', arg)
        if not match:
            return None
        out.add((match[1], match[2] or ''))
    return out or None


def executed(command):
    """Return explicit selections and uncertainty without executing or expanding shell text."""
    # Compound commands, redirections and variable expansion may change cwd/inputs or hide invocations.
    # A literal single invocation is sufficient evidence for selector overlap, never input equivalence.
    if any(c in command for c in '$`\n;|&<>'):
        return set(), bool(TESTS.search(command))
    try:
        argv = shlex.split(command)
    except ValueError:
        return set(), True
    if not argv or argv[0] in {'cat', 'grep', 'rg', 'sed', 'head', 'tail', 'ls', 'printf', 'echo'} or '--plan' in argv:
        return set(), False
    if argv[:2] in (['bash', '-n'], ['sh', '-n']) or (argv[0] == 'git' and len(argv) > 1 and argv[1] in {'diff', 'show', 'status', 'log', 'ls-files'}):
        return set(), False
    selection = selectors(argv)
    return (selection, False) if selection is not None else (set(), bool(TESTS.search(command)))


class Transcript:
    """Stream large session logs; malformed/truncated input must not become an observed zero."""
    def __init__(self, path):
        self.path, self.valid = path, True

    def __iter__(self):
        try:
            with open(self.path, encoding='utf8') as stream:
                for raw in stream:
                    if not raw.strip():
                        continue
                    event = json.loads(raw)
                    if not isinstance(event, dict):
                        self.valid = False
                        return
                    yield event
        except (OSError, UnicodeError, ValueError):
            self.valid = False


def turn_kind(slot, resumed):
    # WORKER|unit-id|call-tag — unit names such as 01-fix-overlaps are not call tags.
    tag = slot[2] if len(slot) == 3 else ''
    if re.fullmatch(r'(?:test-fix|verify-fix|fix)(?:[-:].*)?', tag):
        return 'fix'
    return 'resume' if resumed else 'first'


def turns(work, transcripts):
    cost = {r.get('request_id'): r for r in lines(f'{work}/usage.jsonl') if r.get('role') == 'WORKER'}
    for path in sorted(glob.glob(f'{work}/native-agent/requests/*.json')):
        req = json.load(open(path, encoding='utf8'))
        if req.get('role') != 'WORKER' or not (req.get('dispatched_at') and req.get('result_ready_at')):
            continue
        slot = (req.get('slot') or '').split('|')
        unit = next((s for s in slot if re.match(r'^\d\d-', s)), None)
        spec = f'{work}/units/{unit}/unit.json'
        if not unit or not os.path.exists(spec):
            continue
        want = selectors(json.load(open(spec, encoding='utf8'))['targeted_test']['argv'])
        start, end = when(req['dispatched_at']), when(req['result_ready_at'])
        used = cost.get(req.get('request_id'), {})
        turn = {'feature': req.get('feature_id') or os.path.basename(os.path.dirname(work)), 'unit': unit, 'model': req.get('model'),
                'rule': 'unknown',
                'kind': turn_kind(slot, req.get('resume_agent_id')),
                'listed': len(want) if want is not None else None, 'start': start, 'end': end, 'wall_sec': end - start,
                'cost_usd': used.get('cost_usd') or used.get('estimated_cost_usd'), 'observed': False,
                'comparison': 'selector_overlap_candidate', 'input_equivalence': 'unverified'}
        transcript = transcripts.get(req.get('dispatched_agent_id'))
        events = Transcript(transcript) if transcript else None
        if events and want:
            open_calls, covered, whole, whole_sec, part_sec = {}, set(), 0, 0.0, 0.0
            complete, in_window, uncertain, ended = True, False, False, False
            turn['rule'] = 'old'
            for event in events:
                stamp = event.get('timestamp')
                if not stamp:
                    complete = False
                    continue
                try:
                    at = when(stamp)
                except (ValueError, AttributeError, TypeError):
                    complete = False
                    continue
                if at > end + 2:
                    continue
                # 규칙은 세션의 첫 전달에만 실리고 이어지는 턴에는 생략된다 — 이 턴이 끝나기 전까지의 전사에서 찾는다
                if turn['rule'] == 'old' and any(n in json.dumps(event, ensure_ascii=False) for n in NEW_RULE):
                    turn['rule'] = 'new'
                if at < start - 2:
                    continue
                in_window = True
                message = event.get('message') or {}
                if not isinstance(message, dict):
                    complete = False
                    continue
                if message.get('stop_reason') == 'end_turn' or event.get('type') == 'result':
                    ended = True
                content = message.get('content') or []
                if not isinstance(content, (list, str)):
                    complete = False
                    continue
                for block in content:
                    if not isinstance(block, dict):
                        continue
                    if block.get('type') == 'tool_use' and block.get('name') == 'Bash':
                        ended = False
                        value = block.get('input')
                        if not isinstance(value, dict) or not isinstance(value.get('command'), str) or not isinstance(block.get('id'), str):
                            complete = False
                            continue
                        ran, unknown = executed(value['command'])
                        uncertain |= unknown
                        open_calls[block['id']] = (at, ran)
                    elif block.get('type') == 'tool_result' and block.get('tool_use_id') in open_calls:
                        began, ran = open_calls.pop(block['tool_use_id'])
                        hit = want & ran
                        covered |= hit
                        if hit == want:
                            whole += 1
                            whole_sec += when(stamp) - began
                        elif hit:
                            part_sec += when(stamp) - began
            if events.valid and complete and in_window and ended and not open_calls and not uncertain:
                turn.update(observed=True, whole_runs=whole, covered_all=covered == want, whole_sec=whole_sec, part_sec=part_sec)
            else:
                turn['unobserved_reason'] = 'incomplete_or_ambiguous_transcript'
        else:
            turn['unobserved_reason'] = 'missing_invalid_transcript_or_unresolved_selectors'
        yield turn


def main():
    args = sys.argv[1:]
    as_json = '--json' in args
    least = int(args[args.index('--min') + 1]) if '--min' in args else 20
    skip = {args.index('--min') + 1} if '--min' in args else set()
    works = [a.rstrip('/') for i, a in enumerate(args) if not a.startswith('--') and i not in skip]
    if not works:
        sys.exit(__doc__)
    home = os.path.expanduser('~/.claude/projects/*/*/subagents/agent-*.jsonl')
    transcripts = {os.path.basename(f)[6:-6]: f for f in glob.glob(home)}
    rows, features = [], []
    for work in works:
        mine = list(turns(work, transcripts))
        rows += mine
        if not mine:
            continue
        history = runner_history(work, {t['unit'] for t in mine})
        features.append({'feature': mine[0]['feature'], 'rules': sorted({t['rule'] for t in mine}), 'worker_turns': len(mine),
                         'fix_turns': sum(t['kind'] == 'fix' for t in mine), 'units': len({t['unit'] for t in mine}),
                         **history,
                         'worker_min': round(sum(t['wall_sec'] for t in mine) / 60, 1),
                         'elapsed_min': round((max(t['end'] for t in mine) - min(t['start'] for t in mine)) / 60, 1)})
    if as_json:
        print(json.dumps({'turns': rows, 'features': features}, ensure_ascii=False))
        return
    seen = [t for t in rows if t['observed']]
    print(f'워커 턴 {len(rows)}, 관측 {len(seen)}, 미관측 {len(rows) - len(seen)}')
    cells = collections.defaultdict(list)
    for t in seen:
        cells[(t['model'], t['kind'], '3+' if t['listed'] >= 3 else '1-2', t['rule'])].append(t)
    print('모델 | 턴 | 목록 | 규칙 | 턴 수 | 전체 선택자가 일치한 후보 턴 | 선택자 누적 일치 후보 턴 | 일치 명령 대기시간(분, 전체/일부; 입력 동등성 미확인) | 턴당 워커 시간(분) | 턴당 비용($)')
    for key in sorted(cells, key=str):
        group = cells[key]
        n = len(group)
        costs = [t['cost_usd'] for t in group if t['cost_usd'] is not None]
        print(' | '.join(map(str, key)), '|', n, '|', f"{sum(t['whole_runs'] > 0 for t in group)}/{n}", '|', f"{sum(t['covered_all'] for t in group)}/{n}", '|',
              f"{sum(t['whole_sec'] for t in group) / 60:.0f}/{sum(t['part_sec'] for t in group) / 60:.0f}", '|', f"{sum(t['wall_sec'] for t in group) / 60 / n:.1f}", '|',
              f'{sum(costs) / len(costs):.2f} (관측 {len(costs)})' if costs else '미관측')
    for cell in sorted({k[:3] for k in cells}, key=str):
        old, new = len(cells.get(cell + ('old',), [])), len(cells.get(cell + ('new',), []))
        if old < least or new < least:
            print(f"미확인: {' · '.join(cell)} — 비교 표본 부족(old {old}, new {new}, 기준 {least})")
    print('피처 | 규칙 | unit | 워커 턴 | 수정 턴 | 러너 테스트(실패) | 워커 시간(분) | 첫 요청부터 마지막 결과까지(분, 사용자 대기 포함)')
    for f in features:
        print(f"{f['feature']} | {'+'.join(f['rules'])} | {f['units']} | {f['worker_turns']} | {f['fix_turns']} | {runner_history_text(f)} | {f['worker_min']} | {f['elapsed_min']}")


if __name__ == "__main__":
    main()
