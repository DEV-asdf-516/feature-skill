"""Offline timing and outcome accounting on tiny synthetic worktrees."""
from datetime import datetime, timezone
from pathlib import Path
import json
import tempfile
import unittest

from tools import feature_runs as runs


def iso(seconds):
    return datetime.fromtimestamp(seconds, timezone.utc).isoformat()


def write(path, item):
    path.parent.mkdir(parents=True, exist_ok=True)
    path.write_text(json.dumps(item))


class FeatureRunsTest(unittest.TestCase):
    def test_overlapping_parent_wait_and_worker_are_not_double_counted(self):
        events = [dict(at=iso(10), status='NEED_USER'), dict(at=iso(30), status='RUNNING', stage='worker'),
                  dict(at=iso(60), status='DONE')]
        requests = [dict(dispatched_at=iso(25), result_ready_at=iso(45), role='WORKER')]
        self.assertEqual(runs.partition(events, requests, [(15, 50)], 10, 90, timezone.utc),
                         dict(need_user=5, question=10, native_worker=20, runner_worker=15, done=30))

    def test_completed_foreground_handoff_without_posttool_timestamp(self):
        requests = [dict(state='CONSUMED', dispatch_attempt={'at': iso(5)}, result_ready_at=iso(9),
                         role='WORKER'), dict(state='ABANDONED', dispatch_attempt={'at': iso(9)},
                                              role='WORKER')]
        self.assertEqual(runs.partition([], requests, [], 5, 12, timezone.utc),
                         dict(native_worker=4, unknown=3))

    def test_command_repetition_is_not_input_equivalence(self):
        passed = dict(argv=['x', 'a b'], tree='first', status='PASS')
        observed = runs.repeat_counts([passed, dict(passed, tree='second'), dict(passed, tree=None),
                                       dict(passed, argv=['x a', 'b']), dict(passed, status='FAIL'), {}])
        self.assertEqual(observed, dict(runs=6, repeated_command=3, missing_command=1, missing_tree=2,
                                       repeated_snapshot=1, after_snapshot_pass=1))

    def test_closed_history_only(self):
        events = [dict(at=iso(5), status='NATIVE_AGENT_REQUIRED'),
                  dict(at=iso(20), status='RUNNING', stage='verify')]
        self.assertEqual(runs.partition(events, [], [], 12, 18, timezone.utc),
                         {'native_agent_required': 6})

    def test_final_retries_track_failures_and_missing_evidence(self):
        passed = dict(status='PASS', tree='same', duration_sec=5)
        work = runs.verification_work([dict(passed, status='FAIL'), passed,
                                       dict(passed, tree=None), dict(passed, duration_sec=None)])
        self.assertEqual(work, dict(runs=4, duration_s=15, nonpass_s=5, repeated_tree=2,
                                    repeated_tree_s=5, after_pass=1, after_pass_s=0,
                                    missing_duration=1, missing_tree=1))

    def test_late_events_are_not_used_to_rewrite_an_earlier_snapshot(self):
        with tempfile.TemporaryDirectory() as tmp:
            root = Path(tmp)
            wd = root / '.agent-work'
            write(wd / 'feature.json', dict(created_at=iso(10), feature='live', main_root=str(root)))
            write(wd / 'run-state.json', dict(status='DONE', updated_at=iso(70), history=[
                dict(at=iso(10), status='RUNNING', stage='review'),
                dict(at=iso(30), status='NEED_USER', reason='REVIEW_ESCALATION'),
                dict(at=iso(60), status='RUNNING', stage='verify'),
                dict(at=iso(70), status='DONE')]))
            write(wd / 'usage.jsonl', dict(recorded_at=iso(50), invocation_id='later', cli='codex'))
            write(wd / 'reviews/verify.history.jsonl', dict(at=iso(68), status='PASS'))
            bounds = (datetime.fromisoformat(iso(0)), datetime.fromisoformat(iso(50)))
            key, attempts = next(iter(runs.inventory([wd], *bounds).items()))
            data = runs.evidence(attempts, timezone.utc)
            item = runs.summarize_run(key, attempts, data, bounds, ({}, {}))
            self.assertEqual(item['status'], 'NEED_USER')
            self.assertEqual(item['core_s'], 20)
            self.assertEqual(item['verify'], 0)
            self.assertEqual(item['codex_calls'], 0)

    def test_same_bootstrap_in_linked_checkout_counts_once(self):
        with tempfile.TemporaryDirectory() as tmp:
            base = Path(tmp)
            repo = base / 'sample'
            other = repo / '.claude/worktrees/other'
            (repo / '.git').mkdir(parents=True)
            other.mkdir(parents=True)
            (other / '.git').touch()
            for root, result, end in [(repo, 'CONFLICT', 40), (other, 'FINALIZED', 51)]:
                dest = root / '.agent-work/archive/worktree/same/attempt'
                wd = dest / 'agent-work'
                write(wd / 'feature.json', dict(created_at=iso(10), feature='same', main_root=str(repo)))
                write(wd / 'run-state.json', dict(status='DONE', history=[
                    dict(at=iso(10), status='RUNNING', stage='review'), dict(at=iso(25), status='DONE')]))
                write(wd / 'parent-sessions.jsonl', dict(session_id='session'))
                write(dest / 'finalize.json', dict(updated_at=iso(end), finalized_at=iso(end), status=result))
            write(repo / '.agent-work/feature.json',
                  dict(created_at=iso(70), feature='same', main_root=str(repo)))
            write(repo / '.agent-work/run-state.json', dict(status='NEED_DOCS', updated_at=iso(75)))
            command = dict(type='tool_use', name='Bash', input=dict(
                command='bash feature-run.sh --feature same --finalize'))
            write(base / 'logs/project/session.jsonl', dict(type='assistant', sessionId='session',
                  timestamp=iso(48), message=dict(content=[command])))
            result = runs.audit(base, base / 'logs', datetime.fromisoformat(iso(0)),
                                datetime.fromisoformat(iso(90)))
            self.assertEqual(result['total']['runs'], 2)
            self.assertEqual(result['total']['finalized'], 1)
            self.assertEqual(result['total']['core_s'], 15)
            self.assertEqual(result['total']['finalize_command_s'], 3)
            self.assertEqual(result['runs'][0]['conflicts'], 1)
            self.assertNotIn('bash feature-run', json.dumps(result))
