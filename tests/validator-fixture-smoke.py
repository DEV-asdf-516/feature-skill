#!/usr/bin/env python3
"""Paid calls 없이 fixture 입력과 gate/full 일대일 비교를 검증한다."""
import copy
import json
import os
from pathlib import Path
import re
import subprocess
import tempfile

ROOT = Path(__file__).resolve().parents[1]
CASES = ROOT / 'tests/validator-cases'
FC_BIN = Path(os.environ.get('FEATURE_SMOKE_RUNTIME_DIR') or ROOT / '.claude/skills/feature/bin') / 'feature-contract'   # 스테이징된 Rust 런타임(tests/run-smokes.sh)
FEATURE_ID = 'validator-case'   # tests/validator-regression.sh 의 VALIDATOR_FEATURE_ID


def decode(path):
    return json.loads(subprocess.run([str(FC_BIN), 'decode', str(path)], capture_output=True, text=True, check=True).stdout)


def contract_check(case, path, stage):
    """사례 디렉터리를 worktree 로 보고 계약 검사기를 돌린다(근거 줄 범위·verbatim·TRACE 포함). 진단이 없으면 빈 문자열."""
    run = subprocess.run([str(FC_BIN), 'check', '--stage', stage, '--feature-id', FEATURE_ID, '--worktree', str(case),
                          '--request-txt', str(case / 'input/request.txt'), '--journal', str(case / 'input/decisions.jsonl'), '/dev/stdin'],
                         input=json.dumps(decode(path)), capture_output=True, text=True)
    return '' if run.returncode == 0 else run.stdout + run.stderr


def evidence(contract):
    sections = [contract['design']['contracts']] + ([contract['implementation']['points'], contract['approach']['decisions']] if 'approach' in contract else [])
    return [e for records in sections for r in records for e in r['evidence']]


def decision(contract, dec_id):
    return next(d for d in contract['approach']['decisions'] if d['id'] == dec_id)


def compare(result, expected, mode='full', *, reviewer=False):
    driver = 'reviewer-regression.sh' if reviewer else 'validator-regression.sh'
    with tempfile.TemporaryDirectory() as tmp:
        paths = [Path(tmp) / name for name in ('result.json', 'expected.json')]
        for path, data in zip(paths, (result, expected)):
            path.write_text(json.dumps(data))
        return subprocess.run(
            ['bash', str(ROOT / 'tests' / driver), 'compare', *map(str, paths),
             *([] if reviewer else [mode])], capture_output=True
        ).returncode == 0


PROMPTS = ROOT / '.claude/skills/feature/prompts'
DEPTH_LIMIT = re.compile(r'\b(?:one|two|three|single|\d+)[- ](?:level|hop)s?\b|callers of callers|callees of callees|(?:only|no further than|as far as) (?:their |the )?direct(?:ly)? (?:dependent|dependenc|callers|callees)'
                         r'|only (?:for )?files\b[^.]{0,200}\bdirect(?:ly)? depend', re.I)


def paragraph(text, title):
    """제목 있는 문단 하나(다음 **제목.** 문단 전까지)를 돌려준다. 제목이 없거나 둘 이상이면 실패한다."""
    found = re.findall(rf'^\*\*{re.escape(title)}\*\*.*?(?=^\*\*|\Z)', text, re.M | re.S)
    assert len(found) == 1, (title, len(found))
    return found[0]


def assert_reading_scope(text, where):
    """읽기는 단계 수가 아니라 목적으로 제한되고, 읽었다는 사실이 변경 범위·이슈 입장 조건을 넓히지 않는다."""
    scope = paragraph(text, 'Evidence exploration scope.')
    for need in (r'producer → consumer', r'call relations', r'state passing', r'tests · check policies', r'as far as needed to confirm',
                 r'stop exploring .* once it is confirmed or refuted', r'NOT a repository-wide audit', r'latent defects', r'new product requirements',
                 r'does not join the change scope', r'becomes an issue ONLY IF it meets the admission conditions', r'needs no approval or extra round'):
        assert re.search(need, scope), (where, need)


def check_prompt_boundaries():
    impl, design = ((PROMPTS / f'validator-review-{t}.md').read_text() for t in ('impl', 'design'))
    overlays = {p.stem: p.read_text() for p in sorted((PROMPTS / 'validator-overlays').glob('*.md'))}
    assert set(overlays) == {'compact', 'conservative', 'guided'}
    for profile, overlay in {'none': '', **overlays}.items():
        for target, base in (('impl', impl), ('design', design)):
            where, text = (target, profile), base + f'\n\n[VALIDATOR PROFILE: {profile}]\n' + overlay
            # "one level of direct-call passing" 은 값이 소비 지점에 닿는지를 보는 입장 조건이지 읽기 제한이 아니다
            limits = DEPTH_LIMIT.findall(text.replace('(or reaches it through one level of direct-call passing)', ''))
            assert not limits, (where, limits)
            assert_reading_scope(text, where)
            once = ['register a blocking_issue ONLY IF all six conditions below', 'use it ONLY IF all four conditions below', '**ref syntax.**', '`decision:<UD id>`']
            if target == 'impl':
                once += ['- **material decision** —', '- **local implementation expression** —', 'NOT a blocker even if left DELEGATED',
                         'ONLY IF **all** seven admission conditions below', 'Final gate:', 'One root cause is one issue']
                gap = text[text.index('**Material code-spec gap (CODE_SPEC_GAP).**'):text.index('**A choice the documents left open themselves.**')]
                assert re.findall(r'^([①-⑦]) ', gap, re.M) == list('①②③④⑤⑥⑦'), where
            for phrase in once:
                assert text.count(phrase) == 1, (where, phrase, text.count(phrase))
            revise = text[text.index('**REVISE_DOC — register'):text.index('**ASK_USER — ')]
            assert re.findall(r'^(\d)\. ', revise, re.M) == list('123456'), where
    role = (PROMPTS / 'role-rules/reviewer.md').read_text()
    limits = DEPTH_LIMIT.findall(role.replace('(or reaches it through one level of direct-call passing)', ''))
    assert not limits, limits
    assert_reading_scope(role, 'reviewer')
    reviewer = role + (PROMPTS / 'reviewer.md').read_text()
    for phrase in ('**local implementation expression — owned by the worker, NOT an issue.**', 'register an issue ONLY IF all six are satisfied', '**Output format.**', '**action.**'):
        assert reviewer.count(phrase) == 1, phrase
    reuse_rule = (PROMPTS / 'role-rules/worker-reuse.md').read_text()
    for phrase in ('function, constant or utility', 'search the worktree', 'outside the write scope',
                   'matching name, value or shape alone', 'DOC_GAP', 'exact paths', 'empty basis_ref'):
        assert phrase in reuse_rule, phrase
    for template in PROMPTS.glob('worker-*.md'):
        body = template.read_text()
        assert body.count('${REUSE_RULES}') == 1, template
        assert 'do not search the whole repository' not in body, template
    worker = (PROMPTS / 'role-rules/worker-unit.md').read_text() + (PROMPTS / 'worker-unit.md').read_text()
    for phrase in ('**material decision (you do NOT decide)**', '**local implementation expression (you decide)**', 'NOT DOC_GAP: any local implementation expression', 'Output only the specified JSON schema'):
        assert worker.count(phrase) == 1, phrase


    # 기존 계산 재사용(⑤)의 후보는 변경 대상의 직접 호출부·피호출부다 — 읽기가 넓어져도 막을 수 있는 후보는 넓어지지 않는다
    reuse = next(line for line in impl.splitlines() if line.startswith('⑤ **Reuse of existing computation'))
    assert 'among the direct callers · callees of a function the documents name as a change target' in reuse and 'only these are candidates' in reuse and 'read on as needed to confirm it' in reuse
    assert 'a direct caller or callee of those change targets already returns or passes' in overlays['guided']
    for name in ('designer-revise-impl.md', 'designer-revise-design.md'):   # 디자이너도 한 단계 밖의 실패 경로를 거리만으로 거부하지 않는다
        text = (PROMPTS / name).read_text()
        assert 'Does a REACHABLE_FAILURE cite the code on that path (code_refs) and show a concretely reachable failure path? "It might happen" is "no".' in text, name
        assert not DEPTH_LIMIT.findall(text), (name, DEPTH_LIMIT.findall(text))


def check_review_sites():
    cases = ROOT / 'tests/reviewer-cases'
    search = json.loads((cases / 'case-30-cross-unit-search/expected.json').read_text())
    issue = {'action': 'FIX_CODE', 'category': 'REDUNDANT_CODE', 'evidence_type': 'SEMANTIC_REDUNDANCY'}
    found = {'verdict': 'REQUEST_CHANGES', 'issues': [issue]}
    issue['code_refs'] = ['src/cues.mjs:L4-L6', 'src/timeline.mjs:L4-L6']
    assert compare(found, search, reviewer=True)
    issue['code_refs'][0] = 'src/cues.mjs:L14-L16'  # Wrong boundary despite a matching category.
    assert not compare(found, search, reviewer=True)
    issue['code_refs'] = ['src/cues.mjs:L1-L9']
    assert not compare(found, search, reviewer=True)

    flow = json.loads((cases / 'case-31-convention-flow/expected.json').read_text())
    rule = {'action': 'FIX_CODE', 'category': 'CONTRACT_VIOLATION', 'evidence_type': 'DIRECT_MISMATCH'}
    guard = ['src/controller.mts:L7-L7', 'src/state.mts:L2-L6']
    view = ['src/view.mts:L2-L2']
    found['issues'] = [dict(rule, code_refs=refs) for refs in (guard, view)]
    assert compare(found, flow, reviewer=True)
    # One combined finding cannot also satisfy the second expectation.
    found['issues'] = [dict(rule, code_refs=refs) for refs in (guard + view, ['src/test.mts:L1-L1'])]
    assert not compare(found, flow, reviewer=True)


def main():
    check_prompt_boundaries()
    check_review_sites()
    required = {'action': 'REVISE_DOC', 'category': 'REQUIREMENT_CONTRADICTION'}
    security = {'action': 'REVISE_DOC', 'category': 'CHANGE_INTRODUCES_SECURITY_RISK'}
    expected = {'verdict': 'BLOCK', 'issues': [required, security]}
    result = {'verdict': 'BLOCK', 'blocking_issues': [security, required]}
    assert compare(result, expected)  # Order-independent.
    assert not compare(result, {'verdict': 'BLOCK', 'issues': [security, security]})
    wrong = copy.deepcopy(result)
    wrong['blocking_issues'] = [required, required]
    assert compare(wrong, expected, 'gate')
    assert not compare(wrong, expected)
    overlap = {'verdict': 'BLOCK', 'issues': [
        {'action': 'REVISE_DOC'}, security]}
    assert compare(result, overlap)
    assert not compare(wrong, overlap)
    wrong['blocking_issues'][0] = {**required, 'action': 'ASK_USER'}
    assert not compare(wrong, expected, 'gate')
    assert not compare({'verdict': 'PASS', 'blocking_issues': []}, expected, 'gate')
    allowed = {'verdict': 'BLOCK', 'issues': [
        {**required, 'category_any_of': ['REQUIREMENT_CONTRADICTION', 'REQUIREMENT_MISSING']}]}
    del allowed['issues'][0]['category']
    assert compare({'verdict': 'BLOCK', 'blocking_issues': [required]}, allowed)

    schema = json.loads((ROOT / '.claude/skills/feature/schemas/spec-review.schema.json').read_text())
    issue_props = schema['properties']['blocking_issues']['items']['properties']
    assert 'REUSE_DISCOVERY_GAP' in issue_props['category']['enum']
    for case in sorted(CASES.glob('case-*')):
        exp = json.loads((case / 'expected.json').read_text())
        for issue in exp['issues']:  # expected 라벨은 스키마 enum 안의 값이어야 한다
            for field in ('action', 'category', 'evidence_type', 'origin'):
                for value in [issue[field]] if field in issue else issue.get(field + '_any_of', []):
                    assert value in issue_props[field]['enum'], (case, field, value)
        for rel in ('input/request.txt', 'input/contract.toon', 'input/decisions.jsonl'):
            assert (case / rel).is_file(), (case, rel)
        stage = exp['stage'].upper()
        contracts = [case / 'input/contract.toon'] + ([case / 'revised-input/contract.toon'] if 'requires_case' in exp else [])
        for path in contracts:
            contract = decode(path)
            assert contract['feature_id'] == FEATURE_ID and contract['stage'] == stage, (path, contract['feature_id'], contract['stage'])
            # 구조 위반은 모델 전에 막히므로 검증자 사례가 될 수 없다 — 모든 계약이 사례 디렉터리 기준 검사를 통과해야 한다
            assert contract_check(case, path, stage) == '', (path, contract_check(case, path, stage))
            for e in evidence(contract):  # 인용 실재·범위: 근거 파일이 사례 안에 있고 줄 범위가 파일 안이다
                source = case / e['path']
                assert source.is_file(), (path, e['path'])
                assert 1 <= e['start_line'] <= e['end_line'] <= len(source.read_text().splitlines()), (path, e)
            for file, start, end in re.findall(r'((?:src|db)/[\w./-]+|conventions\.md):L(\d+)(?:-L(\d+))?', json.dumps(contract, ensure_ascii=False)):
                source = case / file   # 자연어 값 안의 줄 인용도 실재해야 한다
                assert source.is_file(), (path, file)
                assert 1 <= int(start) <= int(end or start) <= len(source.read_text().splitlines()), (path, file)
        if 'requires_case' in exp:
            control = CASES / exp['requires_case']
            for rel in ('request.txt', 'contract.toon', 'decisions.jsonl'):
                assert (case / 'input' / rel).read_bytes() == (control / 'input' / rel).read_bytes(), (case, rel)
            # 디자이너 대체 입력: candidate(revised-input/contract.toon) 와 disposition 파일 형식의 줄
            for line in (case / 'decisions-round1.jsonl').read_text().splitlines():
                assert sorted(json.loads(line)) == ['disposition', 'issue_id', 'reason'], (case, line)
            # Round 2 사례의 고정 Round 1 리뷰는 현재 계약 버전이어야 한다(러너가 schema_version 불일치를 응답 오류로 거부)
            assert json.loads((case / 'prev-review.json').read_text())['schema_version'] == schema['properties']['schema_version']['enum'][0], case
    # v19 교차 검증 사례: BLOCK 넷 + 과잉 BLOCK 대조군(PASS) 둘. 기대 verdict 와 사례가 쓰는 입력(conventions.md·호출부 src)이 실제로 있는지 본다.
    v19 = {
        'case-25-unrequested-product-behavior': 'BLOCK', 'case-26-missed-direct-caller': 'BLOCK',
        'case-27-explicit-convention-conflict': 'BLOCK', 'case-28-competing-structure-false-evidence': 'BLOCK',
        'case-29-equivalent-expression-pass': 'PASS', 'case-30-derived-technical-change-pass': 'PASS',
    }
    for name, verdict in v19.items():
        exp = json.loads((CASES / name / 'expected.json').read_text())
        assert exp['verdict'] == verdict and len(exp['issues']) == (1 if verdict == 'BLOCK' else 0), name
        assert (CASES / name / 'manual-check.txt').is_file(), name
    for name in ('case-27-explicit-convention-conflict', 'case-29-equivalent-expression-pass'):
        assert (CASES / name / 'conventions.md').is_file(), name
    # 27/29, 25/30 은 같은 request·design·src 위의 대조군이어야 한다(차이는 구현 계약뿐)
    for a, b in (('case-27-explicit-convention-conflict', 'case-29-equivalent-expression-pass'),
                 ('case-25-unrequested-product-behavior', 'case-30-derived-technical-change-pass')):
        ca, cb = (decode(CASES / n / 'input/contract.toon') for n in (a, b))
        assert (CASES / a / 'input/request.txt').read_bytes() == (CASES / b / 'input/request.txt').read_bytes(), (a, b)
        assert ca['request'] == cb['request'] and ca['design'] == cb['design'], (a, b)
        assert sorted(p.name for p in (CASES / a / 'src').iterdir()) == sorted(p.name for p in (CASES / b / 'src').iterdir()), (a, b)
    # v21 기존 계산 결과 재사용 사례: BLOCK 하나 + 대조군 PASS 셋(재사용 / 적용 규칙 없음 / 재사용 불가).
    v21 = {
        'case-31-recompute-existing-result-block': 'BLOCK', 'case-32-reuse-existing-result-pass': 'PASS',
        'case-33-recompute-no-convention-pass': 'PASS', 'case-34-reuse-impossible-pass': 'PASS',
    }
    for name, verdict in v21.items():
        exp = json.loads((CASES / name / 'expected.json').read_text())
        assert exp['stage'] == 'impl' and exp['verdict'] == verdict and len(exp['issues']) == (1 if verdict == 'BLOCK' else 0), name
        assert (CASES / name / 'manual-check.txt').is_file(), name
    c31, c32, c33, c34 = (CASES / n for n in v21)
    k31, k32, k33, k34 = (decode(c / 'input/contract.toon') for c in (c31, c32, c33, c34))
    # 31·32·33 은 같은 request·design·src 위의 대조군이다. 31↔32 는 conventions 도 같고 approach 만 다르며, 33 은 conventions.md 만 없고 approach 는 31 과 같다
    for other, k in ((c32, k32), (c33, k33)):
        assert (c31 / 'input/request.txt').read_bytes() == (other / 'input/request.txt').read_bytes(), other
        assert k31['request'] == k['request'] and k31['design'] == k['design'], other
        assert sorted(p.name for p in (c31 / 'src').iterdir()) == sorted(p.name for p in (other / 'src').iterdir()), other
        for src in (c31 / 'src').iterdir():
            assert src.read_bytes() == (other / 'src' / src.name).read_bytes(), (other, src.name)
    assert (c31 / 'conventions.md').read_bytes() == (c32 / 'conventions.md').read_bytes() == (c34 / 'conventions.md').read_bytes()
    assert not (c33 / 'conventions.md').exists()
    assert k31['approach'] == k33['approach'] and k31['approach'] != k32['approach']
    # 31 은 반환값을 버리고 재계산을 REQUIRED 로, 32 는 반환값 재사용을 REQUIRED 로 적는다. 34 는 기존 반환값이 건수(int)라 재사용이 불가능하다
    assert 'List<ChangeLogEntry> logUpdated' in (c31 / 'src/TaskChangeLogService.java').read_text()
    d31, d32 = decision(k31, 'DEC-002'), decision(k32, 'DEC-002')
    assert d31['mode'] == 'REQUIRED' and 'does not receive the return value of logUpdated' in d31['contract'] and 'reuse' not in d31
    assert d32['mode'] == 'REQUIRED' and d32['reuse']['choice'] == 'REUSE'
    assert 'public int logUpdated' in (c34 / 'src/TaskChangeLogService.java').read_text()
    assert (c31 / 'input/request.txt').read_bytes() == (c34 / 'input/request.txt').read_bytes()
    assert k31['request'] == k34['request'] and k31['design'] == k34['design']
    # v22 컨벤션 결정 단위 대조 사례: 책임 배치 원칙 위반(35) · 규칙을 어긴 참조 구현 인용(36) BLOCK, 위반 부분을 제외한 인용(37) PASS.
    v22 = {
        'case-35-convention-responsibility-placement': 'BLOCK', 'case-36-convention-violating-reference-cited': 'BLOCK',
        'case-37-convention-reference-excluded-pass': 'PASS',
    }
    for name, verdict in v22.items():
        exp = json.loads((CASES / name / 'expected.json').read_text())
        assert exp['stage'] == 'impl' and exp['verdict'] == verdict and len(exp['issues']) == (1 if verdict == 'BLOCK' else 0), name
        assert (CASES / name / 'manual-check.txt').is_file() and (CASES / name / 'conventions.md').is_file(), name
    c35, c36, c37 = (CASES / n for n in v22)
    k35, k36, k37 = (decode(c / 'input/contract.toon') for c in (c35, c36, c37))
    assert (c35 / 'conventions.md').read_bytes() == (c36 / 'conventions.md').read_bytes() == (c37 / 'conventions.md').read_bytes()
    assert (c36 / 'input/request.txt').read_bytes() == (c37 / 'input/request.txt').read_bytes()
    for section in ('request', 'design', 'implementation', 'units'):   # 36↔37 은 approach 만 다르다
        assert k36[section] == k37[section], section
    for rel in ('src/StockImportMessage.java', 'src/StockChange.java'):
        assert (c36 / rel).read_bytes() == (c37 / rel).read_bytes(), rel
    assert k36['approach'] != k37['approach']
    assert 'boolean missing' in (c36 / 'src/StockImportMessage.java').read_text()
    cited = lambda k: {(e['path'], e['start_line'], e['end_line']) for e in evidence(k)}
    assert ('src/StockImportMessage.java', 3, 12) in cited(k36) and not any(s == 3 and e == 12 for _, s, e in cited(k37))
    assert 'change.type()' in decision(k35, 'DEC-002')['contract']
    impl_prompt = (ROOT / '.claude/skills/feature/prompts/validator-review-impl.md').read_text()
    assert 'Reuse of existing computation · judgment results' in impl_prompt and 'Check only the five below' in impl_prompt
    assert 'Perform this comparison per decision' in impl_prompt and 'line ranges of reference implementations the documents cite' in impl_prompt
    guided = (ROOT / '.claude/skills/feature/prompts/validator-overlays/guided.md').read_text()
    assert 'already returns or passes a result with the same meaning' in guided and 'these five checks' in guided
    # 필수 변경 경로·대상 환경 런타임 주장은 다섯 대조 밖의 독립 문단이다 — 인용한 근거가 있을 때만 막는다(DEC-012)
    assert '**Required change paths.**' in impl_prompt and 'registering, exporting or wiring that element' in impl_prompt
    assert 'Block a missing required path ONLY IF you can cite the repository site or rule that establishes it' in impl_prompt
    design_prompt = (ROOT / '.claude/skills/feature/prompts/validator-review-design.md').read_text()
    for text in (impl_prompt, design_prompt):
        assert '**Runtime-behavior claims about the target system.**' in text and 'names the target environment' in text
        assert 'rests on a runtime claim that is unconfirmed in this sense' in text
        assert not re.search('[\uac00-\ud7a3]', text)
    assert impl_prompt.index('⑥ **Guarantees outside the code') < impl_prompt.index('**Required change paths.**') < impl_prompt.index('**Category priority')
    for prompt in ('designer-revise-impl.md', 'designer-revise-design.md'):   # 디자이너 수용 기준 = 검증자 근거 범위
        text = (ROOT / '.claude/skills/feature/prompts' / prompt).read_text()
        assert 'explicit project convention rule' in text and 'merely because the same rule is not repeated' in text, prompt
    # 리뷰어 v17 대조 사례(같은 conventions·base 위에서 changed 만 다르다) + 프롬프트의 DOC_GAP 설명
    RCASES = ROOT / 'tests/reviewer-cases'
    r27, r28, r29 = (RCASES / n for n in ('case-27-convention-recompute-existing-result', 'case-28-convention-existing-result-consumed', 'case-29-convention-recompute-required-by-doc'))
    rexp = [json.loads((c / 'expected.json').read_text()) for c in (r27, r28, r29)]
    assert [e['verdict'] for e in rexp] == ['REQUEST_CHANGES', 'APPROVE', 'REQUEST_CHANGES']
    assert rexp[0]['issues'][0]['action'] == 'FIX_CODE' and rexp[1]['issues'] == [] and rexp[2]['issues'] == [{'action': 'DOC_GAP'}]
    for other in (r28, r29):
        assert (r27 / 'base/conventions.md').read_bytes() == (other / 'base/conventions.md').read_bytes(), other
        for src in (r27 / 'base/src').glob('*.java'):
            assert src.read_bytes() == (other / 'base/src' / src.name).read_bytes(), (other, src.name)
    k27, k28, k29 = (decode(c / '.agent-work/contract.toon') for c in (r27, r28, r29))
    assert (r27 / '.agent-work/contract.toon').read_bytes() == (r28 / '.agent-work/contract.toon').read_bytes()   # 27↔28: 계약 같고 코드만 다르다
    assert k27['approach'] != k29['approach'] and all(k27[s] == k29[s] for s in ('request', 'design', 'implementation', 'units'))   # 27↔29: approach 만 다르다
    assert (r27 / 'changed/src/TaskService.java').read_bytes() == (r29 / 'changed/src/TaskService.java').read_bytes()   # 27↔29: 코드 같고 문서만 다르다
    assert (r27 / 'changed/src/TaskService.java').read_bytes() != (r28 / 'changed/src/TaskService.java').read_bytes()
    review_schema = json.loads((ROOT / '.claude/skills/feature/schemas/impl-review.schema.json').read_text())
    config = (ROOT / '.claude/skills/feature/scripts/lib/runtime.sh').read_text()
    assert review_schema['properties']['schema_version']['enum'] == [int(re.search(r'^REVIEWER_CONTRACT_VERSION=(\d+)', config, re.M).group(1))]
    for case in sorted(RCASES.glob('case-*')):
        if (case / 'prev-review.json').is_file():
            assert json.loads((case / 'prev-review.json').read_text())['schema_version'] == review_schema['properties']['schema_version']['enum'][0], case
    # 리뷰어 지시 전체 = 라운드 템플릿 + 고정 지시(prompts/role-rules/reviewer.md — 같은 세션에서는 한 번만 전달된다)
    reviewer = (ROOT / '.claude/skills/feature/prompts/reviewer.md').read_text() + (ROOT / '.claude/skills/feature/prompts/role-rules/reviewer.md').read_text()
    assert 'Rules on reusing existing computation · judgment results' in reviewer and 'user escalation' in reviewer and 'document author' not in reviewer
    # 리뷰어·워커 사례 계약: 구조 위반은 모델 전에 막히므로 모든 계약이 사례 기준선(base/) 기준 검사를 통과해야 한다
    for cases_dir, fid in ((RCASES, 'reviewer-case'), (ROOT / 'tests/worker-cases', 'worker-case')):
        for case in sorted(cases_dir.glob('case-*')):
            aw = case / '.agent-work'
            for rel in ('request.txt', 'contract.toon', 'decisions.jsonl'):
                assert (aw / rel).is_file(), (case, rel)
            contract = decode(aw / 'contract.toon')
            assert contract['feature_id'] == fid and contract['stage'] == 'IMPL', case
            if case.name == 'case-30-cross-unit-search':
                assert [u['implementation_refs'] for u in contract['units']] == [['IMP-001'], ['IMP-002']]
                assert [p['changes'][0]['path'] for p in contract['implementation']['points']] == ['src/timeline.mjs', 'src/cues.mjs']
            else:
                assert len(contract['units']) == 1, case
            run = subprocess.run([str(FC_BIN), 'check', '--stage', 'IMPL', '--feature-id', fid, '--worktree', str(case / 'base'),
                                  '--request-txt', str(aw / 'request.txt'), '--journal', str(aw / 'decisions.jsonl'), '/dev/stdin'],
                                 input=json.dumps(contract), capture_output=True, text=True)
            assert run.returncode == 0, (case, run.stdout + run.stderr)
            if (case / 'prev-review.json').is_file():   # Round 2 수정자 대체는 수정자 disposition 파일 형식이다
                for line in (case / 'decisions-round1.jsonl').read_text().splitlines():
                    assert sorted(json.loads(line)) == ['disposition', 'issue_id', 'reason'], (case, line)
    for name, root_dir in (('reviewer-regression.sh', 'reviewer-cases'), ('worker-regression.sh', 'worker-cases')):
        text = (ROOT / 'tests' / name).read_text()   # 하네스는 계약 입력만 적재해 수용 경로로 정본을 만든다(구 .agent-work 파일을 통째로 복사하지 않는다)
        assert 'contract_fixture_accept "$target"' in text and '.agent-work/"*' not in text, name
    harness = (ROOT / 'tests/validator-regression.sh').read_text()
    assert 'cp "$case_dir/conventions.md" "$target/conventions.md"' in harness  # 하니스가 conventions 를 검증자에게 전달
    # 하네스는 계약 입력만 적재해 러너의 수용 경로로 정본을 만든다(구 Markdown fixture 는 복사하지 않는다)
    assert 'contract_fixture_accept "$target"' in harness and 'input/"*.md' not in harness and 'revised-input/"*.md' not in harness
    assert schema['properties']['schema_version']['enum'] == [int(re.search(r'^VALIDATOR_CONTRACT_VERSION=(\d+)', (ROOT / '.claude/skills/feature/scripts/lib/runtime.sh').read_text(), re.M).group(1))]
    for prompt in ('validator-review-impl.md', 'validator-review-design.md'):
        text = (ROOT / '.claude/skills/feature/prompts' / prompt).read_text()
        assert 'Cross-check of document claims' in text and '${PROJECT_CONVENTIONS}' in text, prompt
    print('fixture inputs, refs, gate/full and one-to-one matching: OK')


if __name__ == '__main__':
    main()
