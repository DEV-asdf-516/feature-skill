#!/usr/bin/env python3
"""워커가 러너 몫의 targeted test 를 먼저 돌린 양을 이미 있는 기록에서 센다(읽기 전용, 모델·테스트 실행 0회).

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
import sys

RUNNERS = re.compile(r'^(?:(?:time|command|env|nice|caffeinate|timeout\s+\S+)\s+|[A-Za-z_]\w*=\S*\s+)*'
                     r'(?:(?:ba|z)?sh\s+(?!-n\b)|\./|npx\s|npm\s|pnpm\s|yarn\s|cargo\s|pytest\b|python3?\s|mvn\s|gradle\s|tests/\S+\.sh)')
TESTS = re.compile(r'run-smokes|smoke-|gradlew|\btest|vitest|jest|tsc|pytest|clippy|e2e|spec')
NEW_RULE = ('Default: when the code is written, return DONE', 'Default: fix it and return')
SKIP = {'bash', 'sh', 'run', 'test', 'exec', 'npx', 'npm', 'pnpm', 'yarn', 'vitest', 'jest', 'run-smokes', 'gradlew'}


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


def wanted(argv):
    out = set()
    for arg in argv[1:]:
        if arg.startswith('-'):
            continue
        for part in re.split(r'[\s,]+', arg.split('::')[0]):
            name = re.sub(r'\.sh(:.*)?$', '', os.path.basename(part))
            if len(name) > 3 and name not in SKIP:
                out.add(name)
    return out


def executed(command):
    """명령에서 테스트를 실행하는 조각만 이은 글. 읽기(cat·grep·sed)와 계획 출력(--plan)은 뺀다."""
    kept = []
    for part in re.split(r'&&|\|\||[;|\n]|\bdo\b|\bthen\b', command):
        part = part.strip().lstrip('({ ')
        if RUNNERS.match(part) and TESTS.search(part) and '--plan' not in part:
            kept.append(command if '$' in part else part)   # 변수로 돌리는 반복문은 이름이 다른 조각에 있다
    return ' '.join(kept)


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
        want = wanted(json.load(open(spec, encoding='utf8'))['targeted_test']['argv'])
        start, end = when(req['dispatched_at']), when(req['result_ready_at'])
        used = cost.get(req.get('request_id'), {})
        turn = {'feature': req.get('feature_id') or os.path.basename(os.path.dirname(work)), 'unit': unit, 'model': req.get('model'),
                'rule': 'unknown',
                'kind': 'fix' if any('fix' in s for s in slot) else 'resume' if req.get('resume_agent_id') else 'first',
                'listed': len(want), 'start': start, 'end': end, 'wall_sec': end - start,
                'cost_usd': used.get('cost_usd') or used.get('estimated_cost_usd'), 'observed': False}
        transcript = transcripts.get(req.get('dispatched_agent_id'))
        if transcript and want:
            open_calls, covered, whole, whole_sec, part_sec = {}, set(), 0, 0.0, 0.0
            turn['rule'] = 'old'
            for event in lines(transcript):
                stamp = event.get('timestamp')
                if not stamp or when(stamp) > end + 2:
                    continue
                # 규칙은 세션의 첫 전달에만 실리고 이어지는 턴에는 생략된다 — 이 턴이 끝나기 전까지의 전사에서 찾는다
                if turn['rule'] == 'old' and any(n in json.dumps(event, ensure_ascii=False) for n in NEW_RULE):
                    turn['rule'] = 'new'
                if when(stamp) < start - 2:
                    continue
                for block in (event.get('message') or {}).get('content') or []:
                    if not isinstance(block, dict):
                        continue
                    if block.get('type') == 'tool_use' and block.get('name') == 'Bash':
                        open_calls[block['id']] = (when(stamp), executed(block['input'].get('command', '')))
                    elif block.get('type') == 'tool_result' and block.get('tool_use_id') in open_calls:
                        began, ran = open_calls.pop(block['tool_use_id'])
                        hit = {w for w in want if w in ran}
                        covered |= hit
                        if hit == want:
                            whole += 1
                            whole_sec += when(stamp) - began
                        elif hit:
                            part_sec += when(stamp) - began
            turn.update(observed=True, whole_runs=whole, covered_all=covered == want, whole_sec=whole_sec, part_sec=part_sec)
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
        results = [r.get('status') for f in glob.glob(f'{work}/units/*/targeted-test.history.jsonl') for r in lines(f)]
        features.append({'feature': mine[0]['feature'], 'rules': sorted({t['rule'] for t in mine}), 'worker_turns': len(mine),
                         'fix_turns': sum(t['kind'] == 'fix' for t in mine), 'units': len({t['unit'] for t in mine}),
                         'runner_tests': len(results), 'runner_failures': results.count('FAIL'),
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
    print('모델 | 턴 | 목록 | 규칙 | 턴 수 | 목록 전체를 한 명령으로 먼저 돌린 턴 | 나눠서라도 다 돌린 턴 | 겹친 시간(분, 전체/일부) | 턴당 워커 시간(분) | 턴당 비용($)')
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
        print(f"{f['feature']} | {'+'.join(f['rules'])} | {f['units']} | {f['worker_turns']} | {f['fix_turns']} | {f['runner_tests']}({f['runner_failures']}) | {f['worker_min']} | {f['elapsed_min']}")


main()
