"""Build synthetic child transcripts from goal.md's observed call totals.

The records below are fixtures, not copies of an operator's transcript.
"""
import json
import sys

FABLE = 'claude-fable-5-2'
OPUS = 'claude-opus-5-5'
# case, model, requests, input, output, cache read, cache write, missing 5m,
# Advisor input, Advisor output, expected total USD
ROWS = (
    ('010-design', FABLE, 7, 16, 13086, 358620, 69445, 861, 58914, 7427, 2.0581340),
    ('010-impl', FABLE, 7, 16, 19017, 487048, 91645, 1117, 74927, 9798, 2.7660036),
    ('007-design', FABLE, 8, 20, 16503, 754188, 107924, 1507, 93821, 29452, 3.8190056),
    ('007-impl', FABLE, 11, 26, 33365, 1787472, 213797, 5069, 152265, 22197, 5.9362724),
    ('007-worker-1', OPUS, 24, 3437, 93235, 5703781, 368053, 1705, 186014, 17139, 7.0331412),
    ('007-worker-2', OPUS, 7, 939, 31227, 567239, 108531, 1738, 80639, 12914, 2.4460708),
    ('007-worker-3', OPUS, 16, 2342, 103357, 3337651, 308074, 2657, 208553, 26703, 7.0209522),
    ('007-worker-4', OPUS, 15, 2187, 76290, 2787311, 274019, 1839, 195878, 23903, 5.9852492),
    ('007-worker-5', OPUS, 18, 2655, 111493, 3622646, 321453, 2180, 207940, 25789, 7.2673542),
    ('007-worker-6', OPUS, 16, 2343, 62897, 3092552, 261021, 1338, 206519, 21985, 5.7224794),
)
FIELDS = ('input_tokens', 'output_tokens', 'cache_read_input_tokens', 'cache_creation_input_tokens')


def usage(tokens, five=None):
    result = dict(zip(FIELDS, tokens))
    if five is None:
        five = tokens[-1]
    return result | {'cache_creation': {'ephemeral_5m_input_tokens': five, 'ephemeral_1h_input_tokens': 0}}


def requests(row):
    name, model, count, i, o, cr, cw, missing, ai, ao, cost = row
    if name == '010-design':
        first, second = [2, 40, 48141, 12233], [2, 6365, 60374, 861]
    else:
        first, second = [0, 0, 0, missing], [0, 0, 0, missing]
    used = [a + b for a, b in zip(first, second)]
    left = [a - b for a, b in zip([i, o, cr, cw], used)]
    assert min(left) >= 0 and second[-1] == missing
    result = [usage(used, first[-1]) | {'iterations': [
        usage(first) | {'type': 'message', 'model': model},
        usage([ai, ao, 0, 0]) | {'type': 'advisor_message', 'model': FABLE},
        usage(second) | {'type': 'message', 'model': model},
    ]}]
    for idx in range(count - 1):
        result.append(usage([total // (count - 1) + (idx < total % (count - 1)) for total in left]))
    return result


def transcript(index, agent, prompt, report):
    row = ROWS[index]
    model = row[1]
    usages = requests(row)
    def assistant(idx, u, finish=False, streaming=False):
        msg = {'id': f'fixture-{idx}', 'model': model, 'usage': u,
               'stop_reason': None if streaming else ('end_turn' if finish else 'tool_use'),
               'content': [{'type': 'text', 'text': report if finish else '<synthetic>'}]}
        return {'type': 'assistant', 'agentId': agent, 'sessionId': 'sess-main',
                'requestedModel': model, 'effort': 'medium', 'message': msg}
    # The prior invocation uses the same ID and model. Its stale usage must not leak across the handoff.
    print(json.dumps(assistant(0, usage([900000, 0, 0, 0]))))
    print(json.dumps({'type': 'user', 'agentId': agent, 'sessionId': 'sess-main',
                      'message': {'role': 'user', 'content': prompt}}))
    # The first request contains a complete but oversized streaming record before the final one.
    print(json.dumps(assistant(0, usage([800000, 0, 0, 0]), streaming=True)))
    for idx, item in enumerate(usages):
        print(json.dumps(assistant(idx, item, idx == len(usages) - 1)))


if len(sys.argv) == 1:
    for index, row in enumerate(ROWS):
        print(index, row[0], row[1], row[2], row[-1])
else:
    transcript(int(sys.argv[1]), *sys.argv[2:])
