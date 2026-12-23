#!/usr/bin/env bash
# 기록만 읽는 선택자 중복 후보 계측. 모델/스모크 실행 없음.
set -eu
ROOT="$(cd "$(dirname "$0")/.." && pwd)"
python3 - "$ROOT/tests/worker-overlap.py" <<'PY'
import importlib.util, json, os, pathlib, subprocess, sys, tempfile
sys.dont_write_bytecode = True
spec = importlib.util.spec_from_file_location('overlap', sys.argv[1])
m = importlib.util.module_from_spec(spec); spec.loader.exec_module(m)
with tempfile.TemporaryDirectory() as d:
    w = pathlib.Path(d); u = w/'units/01-fix-overlaps'; u.mkdir(parents=True)
    r = w/'native-agent/requests'; r.mkdir(parents=True)
    args = ['bash','tests/run-smokes.sh','--strict-selectors','tests/smoke-contract-change.sh:safety','tests/smoke-contract-change.sh:lifecycle']
    (u/'unit.json').write_text(json.dumps({'targeted_test':{'argv':args}}))
    req = dict(role='WORKER',slot='WORKER|01-fix-overlaps|worker',dispatched_at='2026-01-01T00:00:00Z',result_ready_at='2026-01-01T00:01:02Z',dispatched_agent_id='a')
    (r/'r.json').write_text(json.dumps(req)); t = w/'transcript.jsonl'
    def run(command, damage=None):
        events = [dict(timestamp='2026-01-01T00:00:00Z',message={'content':[dict(type='tool_use',name='Bash',id='x',input={'command':command})]}),
                  dict(timestamp='2026-01-01T00:01:00Z',message={'content':[dict(type='tool_result',tool_use_id='x')]}),
                  dict(timestamp='2026-01-01T00:01:01Z',message={'stop_reason':'end_turn','content':[]} )]
        if damage=='pending': events.pop(1)
        if damage=='unfinished': events.pop()
        t.write_text('\n'.join(map(json.dumps,events)) + ('\n{bad' if damage=='corrupt' else '\n'))
        return next(m.turns(str(w),{'a':str(t)}))
    a=run('bash tests/run-smokes.sh --strict-selectors tests/smoke-contract-change-txn.sh:hold')
    assert a['kind']=='first' and a['listed']==2 and a['observed'] and a['whole_runs']==0 and a['whole_sec']==0 and not a['covered_all'], a
    a=run('bash tests/run-smokes.sh --strict-selectors tests/smoke-contract-change.sh:other')
    assert a['observed'] and not a['covered_all'] and a['whole_sec']==0, a
    a=run(' '.join(args))
    assert a['observed'] and a['whole_runs']==1 and a['whole_sec']==60 and a['covered_all'] and a['input_equivalence']=='unverified', a
    assert m.selectors(['bash','tests/run-smokes.sh','--strict-selectors','./tests/smoke-contract-change.sh:safety'])=={('tests/smoke-contract-change.sh','safety')}
    for command in ('cat tests/smoke-contract-change.sh', 'bash tests/run-smokes.sh --plan --json tests/smoke-contract-change.sh'):
        a=run(command); assert a['observed'] and a['whole_sec']==0, a
    for damage in ('pending','unfinished','corrupt'):
        a=run(' '.join(args),damage); assert not a['observed'], a
    for command in ('bash tests/run-smokes.sh smoke-contract-change', 'for x in smoke-contract-change; do bash tests/run-smokes.sh "$x"; done', 'cd other && '+ ' '.join(args)):
        a=run(command); assert not a['observed'], a
    for slot in ('WORKER|01-fix-overlaps|test-fix-1','WORKER|01-fix-overlaps|verify-fix-2'):
        assert m.turn_kind(slot.split('|'),False)=='fix'
    assert m.turn_kind(['WORKER','01-fix-overlaps','worker'],True)=='resume'
print('[SMOKE PASS] exact files/cases, incomplete records, call tags and candidate-only semantics')
# Actual CLI output must distinguish a readable empty history from missing/partial history.
with tempfile.TemporaryDirectory() as d:
    w = pathlib.Path(d)/'work'; u = w/'units/01-test'; u.mkdir(parents=True)
    r = w/'native-agent/requests'; r.mkdir(parents=True)
    (u/'unit.json').write_text(json.dumps({'targeted_test':{'argv':['bash','tests/smoke-x.sh']}}))
    req = dict(role='WORKER',slot='WORKER|01-test|worker',dispatched_at='2026-01-01T00:00:00Z',result_ready_at='2026-01-01T00:01:00Z')
    (r/'r.json').write_text(json.dumps(req)); h = u/'targeted-test.history.jsonl'
    def cli(json_output=True):
        out = subprocess.check_output([sys.executable, sys.argv[1]] + (['--json'] if json_output else []) + [str(w)],
                                      env=dict(os.environ, HOME=d), text=True)
        return json.loads(out)['features'][0] if json_output else out
    def check(label, raw, count, failed, reason=None):
        if raw is None:
            h.unlink(missing_ok=True)
        else:
            h.write_bytes(raw)
        a = cli()
        assert (a['runner_observed_tests'],a['runner_observed_failures']) == (count,failed), (label,a)
        assert a['runner_history_complete'] == (reason is None), (label,a)
        assert (a['runner_tests'],a['runner_failures']) == ((count,failed) if reason is None else (None,None)), (label,a)
        if reason:
            assert reason in {i['reason'] for i in a['runner_history_issues']}, (label,a)
            assert '미관측(' in cli(False), label
        else:
            assert a['runner_history_issues'] == [], (label,a)
        return a
    check('normal', b'{"status":"FAIL"}\n', 1, 1)
    check('empty', b'', 0, 0)
    check('blank', b' \n\n', 0, 0)
    check('missing', None, 0, 0, 'missing')
    check('truncated', b'{"status":"FA', 0, 0, 'invalid_json')
    a = check('partial', b'{"status":"FAIL"}\n{bad\n{"status":"PASS"}\n', 2, 1, 'invalid_json')
    assert a['runner_history_issues'][0]['line'] == 2, a
    check('encoding', b'{"status":"FAIL"}\n\xff\n{"status":"PASS"}\n', 2, 1, 'invalid_encoding')
    check('shape', b'null\n{"status":"OTHER"}\n', 0, 0, 'invalid_status_record')
    h.unlink(); h.mkdir()
    a = cli(); assert not a['runner_history_complete'] and a['runner_history_issues'][0]['reason']=='unreadable', a
    h.rmdir()
    check('other outcomes', b'{"status":"TIMEOUT"}\n{"status":"INCONCLUSIVE"}\n', 2, 0)
    # One intact unit cannot hide another known unit whose history disappeared.
    other = w/'units/02-missing'; other.mkdir(); (other/'unit.json').write_text('{}')
    a = cli()
    assert a['runner_tests'] is None and a['runner_observed_tests']==2, a
    assert any(i['path']=='units/02-missing/targeted-test.history.jsonl' and i['reason']=='missing' for i in a['runner_history_issues']), a
print('[SMOKE PASS] runner history: valid/empty/missing/truncated/partial/encoding/shape/unreadable, CLI totals vs observed counts')
PY
