import json
from collections import Counter
from datetime import datetime, timedelta, timezone
from pathlib import Path
import tempfile
import unittest

from tools import feature_replay as replay


START = datetime(2026, 12, 1, tzinfo=timezone.utc)


def usage(size, kind='message'):
    return dict(type=kind, input_tokens=1, cache_read_input_tokens=size-2,
                cache_creation_input_tokens=1, output_tokens=5)


def event(kind, second, **msg):
    return dict(type=kind, timestamp=(START + timedelta(seconds=second)).isoformat(), message=msg)


def handoff(name, at):
    return event('user', at, content=f'wrapper\nFEATURE-NATIVE-REQUEST /private/native-{name}.json\nbody')


class ReplayTests(unittest.TestCase):
    def test_message_iterations_do_not_double_charge_or_inflate_peak(self):
        parts = [usage(80000), usage(90000), usage(12000, 'advisor_message')]
        combined = {k: sum(p[k] for p in parts[:2]) for k in replay.FIELDS}
        stats, sizes = replay.decode({'msg': dict(combined, iterations=parts)}, Counter())
        self.assertEqual(sizes, [80000, 90000])
        self.assertEqual(stats['tokens'], 170010)
        self.assertEqual(stats['advisor_tokens'], 12005)
        self.assertIsNone(replay.decode({'msg': dict(combined, iterations=parts[:1])}, Counter()))
        self.assertIsNone(replay.decode({'msg': None}, Counter()))

    def test_eligible_boundaries_and_sensitivity(self):
        def unit(name, size, implements=True):
            return ('repo', name, implements, {}, [size])
        chain = [unit('a', 200000), unit('a', 220000), unit('b', 260000),
                 unit('b', 280000, False), unit(None, 310000), unit('c', 340000)]
        result = replay.simulate([chain], 2000000, 200000, 40000)
        self.assertEqual(result['eligible'], 1)
        self.assertEqual(result['additional_rotations'], 1)
        self.assertEqual(result['projected_saved_tokens'], 4 * 220000)
        cautious = replay.simulate([chain], 2000000, 200000, 40000, 20000, 2)
        self.assertEqual(cautious['projected_saved_tokens'], 4 * 200000 - 2 * 50000)
        separate = replay.simulate([chain[:2], chain[2:]], 2000000, 200000, 40000)
        self.assertEqual(separate['additional_rotations'], 0)
        compacted = replay.simulate([chain[:3] + [unit('b', 50000)]], 2000000, 200000, 40000)
        self.assertEqual(compacted['projected_saved_tokens'], 220000)

    def test_archive_join_bounds_foreign_rows_and_paths(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            repo, projects = root / 'repo', root / 'logs'
            (repo / '.git').mkdir(parents=True)
            work = repo / '.agent-work'
            work.mkdir()
            (work / 'feature.json').write_text(json.dumps(dict(
                feature='private', main_root=str(repo), created_at=START.isoformat())))
            sid, aid = 'session', 'agentid'
            log = projects / 'project' / sid / 'subagents' / f'agent-{aid}.jsonl'
            log.parent.mkdir(parents=True)
            other = root / 'outside.jsonl'
            other.write_text('never read this')
            bad = projects / 'linked' / sid / 'subagents' / log.name
            bad.parent.mkdir(parents=True)
            bad.symlink_to(other)
            def request(name, path=log):
                return dict(cli='claude_native', role='WORKER', request_id='native-' + name,
                            invocation_id='native-' + name, recorded_at=START.isoformat(),
                            parent_session_id=sid, agent_id=aid, label='worker-' + name,
                            unit_id=name, raw_log=str(path))
            rows = [request('a'), request('a'), request('b'), request('c', bad), request('d')]
            (work / 'usage.jsonl').write_text(''.join(json.dumps(x)+'\n' for x in rows))
            events = [handoff('a', 0), event('api-request', 1),
                      event('assistant', 5, id='m', usage=usage(150000)),
                      event('assistant', 6, id='m', usage=usage(210000)),
                      event('user', 7, content=[dict(type='tool_result', content='private')]),
                      dict(event('assistant', 8, id='other', usage=usage(5)), agentId='wrong'),
                      handoff('unknown', 9), event('assistant', 10, id='x', usage=usage(10)),
                      handoff('b', 12), event('assistant', 13, id='n', usage=usage(240000))]
            log.write_text(''.join(json.dumps(x)+'\n' for x in events))
            data = replay.audit(root, projects, START, START + timedelta(days=1))
            self.assertEqual(data['coverage']['worker_handoffs'], 4)
            self.assertEqual(data['coverage']['unmatched'], 1)
            self.assertEqual(data['coverage']['missing_or_untrusted'], 1)
            self.assertEqual(data['coverage']['foreign_rows'], 1)
            observed = data['total']['observed']
            self.assertEqual(observed['tokens'], 450010)
            self.assertEqual(observed['tool_s'], 1)
            self.assertEqual(observed['api_s'], 5)
            self.assertEqual(data['total']['chains'], 2)
            self.assertNotIn('private', json.dumps(data))
            self.assertNotIn('session', json.dumps(data))
