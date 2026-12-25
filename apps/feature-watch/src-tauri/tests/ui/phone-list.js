// Order, rows and details of the phone page.
(() => {
  const { equal, settle } = page;
  const { feature, list, mac, part, row, send, text, toggle } = phone;
  const names = (nodes) => nodes.map((n) => text(n, 'feature'));
  const details = () => phone.asked('/api/detail');
  const detailOf = (key, more = {}) => ({
    key, run: `run-${key}`, cost: { status: 'NOT_AGGREGATED' }, history: [], ...more,
  });
  const costOf = (node) => part(node, 'detail').textContent;
  const done = (key, applied) => feature(key, {
    category: 'FINISHED', label: applied ? '완료, 원본 반영됨' : '완료', status: 'DONE',
    finished: { result: 'DONE', at: mac(-1800), source_applied: applied },
  });
  const waiting = (key, since, more = {}) => feature(key, {
    category: 'ANSWER_NEEDED', label: '답변 필요', attention: true, times: { state_since: mac(-since) }, ...more,
  });

  page.run({
    async 'attention comes first by its wait, then the stable order, then the collapsed finished ones'() {
      equal(phone.stream().path, '/api/events', 'stream');
      equal(phone.state(), '마지막 확인 없음', 'before the first list');
      send(list([
        feature('a1'), waiting('a2', 60), done('a3', false), feature('b1', { project: 'other' }),
        waiting('b2', 900), feature('b3', { category: 'ERROR', label: '실행 환경 오류', attention: true, times: { state_since: mac(-300) } }),
        done('b4', true),
      ], { notices: [{ project: 'gone', code: 'PROJECT_PATH_MISSING' }, { project: 'odd', code: 'NEW_CODE' }] }));
      const top = phone.top();
      equal(top.slice(0, 2).map((n) => n.textContent), [
        'gone: 경로를 찾을 수 없어요. 맥에서 다시 연결하세요', 'odd: 프로젝트 상태를 확인할 수 없어요',
      ], 'notices');
      equal(names(top.slice(2, 7)), ['name-b2', 'name-b3', 'name-a2', 'name-a1', 'name-b1'], 'order');
      const recent = top[7];
      equal([top.length, recent.tagName, recent.className, !!recent.open], [8, 'DETAILS', 'recent', false], 'recent group');
      equal(recent.firstElementChild.textContent, '최근 종료', 'recent title');
      equal(names(recent.children[1].children), ['name-a3', 'name-b4'], 'finished');
      equal([text(row('name-a3'), 'reason'), text(row('name-b4'), 'reason')], ['완료', '완료, 원본 반영됨'], 'results');
      equal(text(row('name-a3'), 'elapsed'), '00:30:00', 'total of a finished run');
      equal(row('name-b2').className, 'run attention', 'tone of a wait');
      equal(row('name-b3').className, 'run problem', 'tone of an error');
      equal([text(row('name-b2'), 'event'), text(row('name-b3'), 'event')], ['답변 대기 15분', '오류 발생 5분 전'], 'waits');
      equal([text(row('name-b1'), 'project'), text(row('name-b1'), 'elapsed')], ['other', '01:00:00'], 'closed row');
    },

    async 'without an unfinished feature the page says so'() {
      send(list([done('a', true)]));
      equal(phone.top()[0].querySelector('h2').textContent, '진행 중인 피처가 없습니다', 'title');
      equal(phone.top().length, 2, 'blank and recent');
      send(list([], { connected: false }));
      equal(phone.top().map((n) => n.className), ['blank'], 'nothing connected');
    },

    async 'a question while running needs an answer without a waiting time, unknown progress has no number'() {
      send(list([
        feature('q', { attention: true, question: true }), feature('w', { progress: { done: 1, total: 3 } }),
        waiting('n', 60, { question: true }),
      ]));
      const asked = row('name-q');
      equal([asked.className, text(asked, 'reason')], ['run attention', '구현 중'], 'row');
      equal([part(asked, 'question').hidden, text(asked, 'question')], [false, '답변 필요'], 'question');
      equal(text(asked, 'event'), '2분 전 활동', 'no wait');
      equal([part(row('name-w'), 'question').hidden, part(row('name-n'), 'question').hidden], [true, true], 'others');
      equal(part(asked, 'unit-count'), null, 'unknown progress');
      equal(text(row('name-w'), 'unit-count'), '구현 유닛 1/3 완료', 'known progress');
      equal(text(row('name-w'), 'stage-list'), '1설계2구현 계약3구현4리뷰5최종 검증', 'stages');
    },

    async 'an expansion asks once, and updates keep the rows, the focus and the scroll position'() {
      const running = () => feature('a', { progress: { done: 1, total: 3 } });
      send(list([running(), feature('b'), feature('c')]));
      const before = details().length;
      const [a, b] = [row('name-a'), row('name-b')];
      toggle(a, true);
      equal(costOf(a).includes('확인 중'), true, 'waiting');
      equal(details().slice(before).map((r) => r.path), ['/api/detail?key=a&run=run-a'], 'request');
      const cost = {
        status: 'AGGREGATED', reported_cost_usd: 1.5, estimated_cost_usd: 0.25, aggregated_at: mac(-60), stale: true,
        main_orchestrator: { status: 'observed', estimated_cost_usd: 2 },
      };
      const history = [{ at: mac(-60), stage: 'worker', status: 'RUNNING' }, { at: null, stage: 'odd', status: null }];
      details()[before].answer(200, detailOf('a', { cost, history }));
      await settle();
      const shown = costText(cost);
      equal([shown.main, shown.note.endsWith('이후 호출 미포함')], ['자식 호출 $1.50 보고 / $0.25 추정', true], 'shared cost text');
      equal(costOf(a).includes(shown.main + shown.note), true, 'cost');
      equal(part(a, 'history').children.map((n) => n.children.map((c) => c.textContent)), [
        [stamp(mac(-60)), '구현', 'RUNNING'], ['확인 불가', 'odd', '확인 불가'],
      ], 'history');

      document.scrollingElement.scrollTop = 120;
      const content = costOf(a);
      send(list([running(), feature('b'), feature('c')]));
      equal(phone.top().map((n) => [n === a, n === b]).slice(0, 2), [[true, false], [false, true]], 'same elements');
      // The first row moves down below a new wait.
      send(list([waiting('z', 60), feature('b'), running(), feature('c')]));
      phone.check();
      equal([row('name-a') === a, a.open, costOf(a) === content], [true, true, true], 'open row');
      equal([!!b.open, document.scrollingElement.scrollTop], [false, 120], 'other row and scroll position');
      equal(details().length, before + 1, 'no request for updates');
      toggle(a, false);
      toggle(a, true);
      equal(details().length, before + 2, 'one per expansion');
      details()[before + 1].answer(200, detailOf('a', { history: null }));
      await settle();
      equal([costOf(a).includes('미집계'), costOf(a).includes('기록을 읽을 수 없어요')], [true, true], 'no aggregation, no history');
      toggle(a, false);
    },

    async 'the cost shows the feature total, its parts, its status and the exclusions'() {
      const block = (requests, usd, unknown) => ({ requests, estimated_cost_usd: usd, cost_unknown_requests: unknown });
      const old = {
        status: 'AGGREGATED', estimated_cost_usd: 10, estimated_observed_invocations: 2, stale: true,
        main_orchestrator: { status: 'partial', estimated_cost_usd: 2, estimated_observed_requests: 2 },
      };
      const total = {
        confirmed_cost_usd: 15, child_confirmed_cost_usd: 10, parent_confirmed_cost_usd: 2, explore_confirmed_cost_usd: 3,
        complete: false, incomplete_reasons: ['parent_shared_cost_unknown', 'explore_not_collected'],
        excluded: {
          parent_shared: block(2, 1, 1), parent_unattributed_in_window: block(1, 2, 0),
          explore_shared: block(1, 3, 0), explore_unattributed: block(1, 3, 0),
        },
      };
      const parent = '부모 세션 $2.00 추정 (부분 집계)';
      equal(costText(old), { main: '$10.00 추정', note: `${parent} / Explore와 피처 합계 미집계 / 이후 호출 미포함` }, 'older summary');
      const cost = { ...old, feature_total: total, explore: { status: 'observed', agents: { linked: 3 } } };
      const main = '$10.00 추정 / 피처 확인 $15.00 (자식 $10.00, 부모 $2.00, Explore $3.00)';
      const excluded = '제외: 공유 $4.00, 미귀속 $5.00';
      const note = `${parent} / 부분 집계: parent_shared_cost_unknown, explore_not_collected / ${excluded} / 이후 호출 미포함`;
      equal(costText(cost), { main, note }, 'partial total');
      const complete = { ...cost, stale: false, feature_total: { ...total, complete: true, incomplete_reasons: [] } };
      equal(costText(complete), { main, note: `${parent} / 완전 집계 / ${excluded}` }, 'complete total');
      equal(costText({ status: 'NOT_AGGREGATED' }), { main: '미집계', note: '' }, 'no summary');

      send(list([feature('a')]));
      toggle(row('name-a'), true);
      details().at(-1).answer(200, detailOf('a', { cost }));
      await settle();
      equal(costOf(row('name-a')).includes(main + note), true, 'phone detail');
      toggle(row('name-a'), false);
    },

    async 'a moved row gets its focus back'() {
      send(list([feature('a'), feature('b')]));
      const summary = part(row('name-a'), 'summary');
      summary.focus();
      send(list([feature('b'), feature('a')]));
      equal(document.activeElement === summary, true, 'focus');
    },

    async 'a new run and a run without a tag are other rows'() {
      send(list([feature('a')]));
      const first = row('name-a');
      toggle(first, true);
      const before = details().length;
      const late = details()[before - 1];
      send(list([feature('a', { run: 'second' })]));
      const second = row('name-a');
      equal([second === first, !!second.open, phone.top().length], [false, false, 1], 'closed new row');
      late.answer(200, detailOf('a', { cost: { status: 'AGGREGATED', reported_cost_usd: 9 } }));
      await settle();
      equal([second.textContent.includes('9.00'), first.textContent.includes('9.00')], [false, false], 'late answer');
      toggle(second, true);
      equal(details().length, before + 1, 'request of the new run');

      send(list([feature('a', { run: null, category: 'UNREADABLE', label: '상태 기록을 읽을 수 없어요' })]));
      const broken = row('name-a');
      const summary = part(broken, 'summary');
      equal([broken.tagName, summary.tagName], ['DIV', 'DIV'], 'not expandable');
      equal([part(broken, 'arrow'), part(broken, 'detail'), part(broken, 'stages')], [null, null, null], 'closed content only');
      equal([broken.listeners.toggle, summary.listeners.click], [undefined, undefined], 'no input');
      equal(text(broken, 'reason'), '상태 기록을 읽을 수 없어요', 'label');
      page.activate(summary);
      send(list([feature('a', { run: null, category: 'UNREADABLE', label: '상태 기록을 읽을 수 없어요' })]));
      equal([row('name-a') === broken, details().length], [true, before + 1], 'kept without a request');
    },

    async 'a failed detail asks to expand again and a foreign or earlier answer changes nothing'() {
      send(list([feature('f')]));
      const node = row('name-f');
      const failed = '불러오지 못했어요. 닫았다가 다시 펼쳐 주세요.';
      const last = () => details()[details().length - 1];
      for (const end of [(r) => r.fail(), (r) => r.answer(404), (r) => r.answer(200, detailOf('other'))]) {
        toggle(node, true);
        end(last());
        await settle();
        equal(costOf(node).includes(failed), true, 'text');
        toggle(node, false);
      }
      toggle(node, true);
      const earlier = last();
      toggle(node, false);
      toggle(node, true);
      const current = last();
      earlier.answer(200, detailOf('f', { cost: { status: 'AGGREGATED', reported_cost_usd: 9 } }));
      await settle();
      equal([costOf(node).includes('9.00'), costOf(node).includes('확인 중')], [false, true], 'earlier answer');
      current.answer(200, detailOf('f'));
      await settle();
      equal([costOf(node).includes('미집계'), costOf(node).includes('기록 없음')], [true, true], 'current answer');

      // Hiding ends the request; the return sends none.
      toggle(node, false);
      toggle(node, true);
      const sent = details().length;
      phone.show('hidden');
      await settle();
      equal([phone.openRequests(), costOf(node).includes(failed)], [0, true], 'hidden');
      phone.show('visible');
      send(list([feature('f')]));
      equal([row('name-f') === node, node.open, details().length], [true, true, sent], 'return');
    },
  });
})();
