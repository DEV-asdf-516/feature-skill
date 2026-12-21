// Connection states, retries, visibility and refresh of the phone page.
(() => {
  const { advance, el, equal, settle } = page;
  const { asked, check, feature, list, mac, openRequests, openStreams, row, seen, send, show, sources, state, stream, text } = phone;
  const local = (iso, seconds) => {
    const at = new Date(iso);
    const parts = [at.getHours(), at.getMinutes(), ...(seconds ? [at.getSeconds()] : [])];
    return parts.map((n) => String(n).padStart(2, '0')).join(':');
  };
  const elapsed = () => text(row('name-a'), 'elapsed');
  const refresh = () => page.activate(el('refresh'));
  const last = (path) => asked(path)[asked(path).length - 1];
  const status = () => asked('/api/snapshot').filter((r) => !r.path.includes('fresh'));
  const live = () => {
    stream().emit('open');
    send(list([feature('a')]));
  };
  // The next stream opens after exactly `seconds`.
  const reconnectsAfter = (seconds, what) => {
    const before = sources.length;
    advance(seconds * 1000 - 1);
    equal([sources.length, openStreams()], [before, 0], `${what}: before ${seconds}s`);
    advance(1);
    equal([sources.length, openStreams()], [before + 1, 1], `${what}: after ${seconds}s`);
  };
  const back = () => {
    show('hidden');
    show('visible');
    live();
  };

  page.run({
    async 'silence of 75 seconds is a lost connection with frozen times'() {
      const observed = mac(-5);
      stream().emit('open');
      send(list([feature('a')]), 5);
      equal([state(), elapsed()], [`마지막 확인 ${local(observed, true)}`, '01:00:00'], 'connected');
      advance(74000);
      equal([elapsed(), openStreams()], ['01:01:14', 1], 'running times');
      advance(1000);
      equal([state(), openStreams()], [`연결 끊김 · ${local(observed)} 기준`, 0], 'lost');
      const frozen = elapsed();
      advance(1000);
      equal(elapsed(), frozen, 'frozen');
      equal(status().length, 0, 'no status request');
      advance(1000);
      equal([openStreams(), elapsed(), state()], [1, frozen, `연결 끊김 · ${local(observed)} 기준`], 'reconnecting');
      live();
      equal([state(), elapsed()], [`마지막 확인 ${local(mac(), true)}`, '01:00:00'], 'connected again');
    },

    async 'an old observation on a live stream is a delay that a newer one ends'() {
      back();
      const observed = mac();
      for (let i = 0; i < 5; i++) {
        advance(30000);
        stream().emit('check', seen(observed));
      }
      equal(state(), `마지막 확인 ${local(observed, true)}`, '150 seconds');
      advance(1000);
      equal([state(), elapsed()], [`갱신 지연 · ${local(observed)} 기준`, '01:02:31'], 'delay with running times');
      check();
      equal(state(), `마지막 확인 ${local(mac(), true)}`, 'newer observation');
    },

    async 'a wrong phone clock changes no value'() {
      for (const skew of [3600000, -3600000]) {
        phone.setSkew(skew);
        back();
        equal([state(), elapsed(), text(row('name-a'), 'event')],
          [`마지막 확인 ${local(mac(), true)}`, '01:00:00', '2분 전 활동'], `skew ${skew}`);
        advance(10000);
        equal(elapsed(), '01:00:10', 'advances');
        refresh();
        last('/api/snapshot?fresh=1').answer(200, {
          ...seen(mac()), sent_at: mac(), pending: false, list: list([feature('a')]),
        });
        await settle();
        equal(state(), `마지막 확인 ${local(mac(), true)}`, 'refreshed');
      }
      phone.setSkew(0);
      back();
    },

    async 'thirty hide and return cycles leave one stream and nothing while hidden'() {
      for (let i = 0; i < 30; i++) {
        // Hide from a live stream, a retry wait, a status request, a refresh and a new stream in turn.
        if (i % 5 === 1) stream().emit('error');
        if (i % 5 === 2) {
          show('hidden');
          show('visible');
          stream().emit('error');
        }
        if (i % 5 === 3) refresh();
        const before = sources.length;
        show('hidden');
        await settle();
        equal([openStreams(), openRequests(), page.timers()], [0, 0, 0], `hidden ${i}`);
        advance(200000);
        equal([sources.length, page.timers()], [before, 0], `still hidden ${i}`);
        show('visible');
        equal([sources.length, openStreams()], [before + 1, 1], `return ${i}`);
        if (i % 5 !== 4) live();
      }
      live();
      equal(state(), `마지막 확인 ${local(mac(), true)}`, 'current list');
    },

    async 'failures wait 2, 4, 8, 16, 32, 60 and 60 seconds, and an event starts again'() {
      back();
      const asks = status().length;
      let failed = 0;
      stream().emit('error');
      equal(status().length, asks, 'a stream that had opened asks nothing');
      for (const seconds of [2, 4, 8, 16, 32, 60, 60]) {
        reconnectsAfter(seconds, 'failure');
        // The browser may report either state; both ask for the status once.
        stream().readyState = failed % 2 ? 2 : 0;
        stream().emit('error');
        equal(status().length, asks + ++failed, 'one status request');
        if (failed % 3) last('/api/snapshot').fail();
        else last('/api/snapshot').answer(failed % 2 ? 200 : 500);
        await settle();
        equal(state().startsWith('연결 끊김 · '), true, 'lost');
      }
      reconnectsAfter(60, 'last');
      live();
      stream().emit('error');
      reconnectsAfter(2, 'after an event');
    },

    async 'a denial stops the retries until the return or a refresh'() {
      for (const readyState of [0, 2]) {
        const deny = async () => {
          stream().readyState = readyState;
          stream().emit('error');
          last('/api/snapshot').answer(403);
          await settle();
          equal([state(), openStreams(), page.timers()], ['접근 거부됨', 0, 0], 'denied');
        };
        back();
        const frozen = elapsed();
        show('hidden');
        show('visible');
        await deny();
        const before = sources.length;
        advance(600000);
        equal([sources.length, elapsed()], [before, frozen], 'no retry');
        show('hidden');
        show('visible');
        equal(sources.length, before + 1, 'return');
        await deny();
        refresh();
        equal([sources.length, openStreams()], [before + 2, 1], 'refresh');
        last('/api/snapshot?fresh=1').answer(403);
        await settle();
        equal([state(), openStreams(), page.timers()], ['접근 거부됨', 0, 0], 'denied refresh');
      }
    },

    async 'a refresh replaces the observation, keeps it on failure and shows a pending one as a delay'() {
      back();
      const streams = sources.length;
      const observed = mac();
      advance(20000);
      refresh();
      refresh();
      equal(asked('/api/snapshot?fresh=1').filter((r) => r.open).length, 1, 'one request');
      equal(el('refresh').getAttribute('aria-busy'), 'true', 'busy');
      last('/api/snapshot?fresh=1').fail();
      await settle();
      equal([state(), el('refresh').getAttribute('aria-busy')], [`마지막 확인 ${local(observed, true)}`, null], 'failure');
      refresh();
      last('/api/snapshot?fresh=1').answer(200, { ...seen(observed), sent_at: mac(), pending: true, list: list([feature('a')]) });
      await settle();
      equal(state(), `갱신 지연 · ${local(observed)} 기준`, 'pending');
      stream().emit('check', seen(observed));
      equal(state(), `갱신 지연 · ${local(observed)} 기준`, 'same observation');
      refresh();
      const newer = mac();
      last('/api/snapshot?fresh=1').answer(200, { ...seen(newer), sent_at: mac(), pending: false, list: list([feature('b')]) });
      await settle();
      equal([state(), !!row('name-b')], [`마지막 확인 ${local(newer, true)}`, true], 'newer');
      // An answer older than the stream changes nothing.
      refresh();
      advance(5000);
      send(list([feature('c')]));
      last('/api/snapshot?fresh=1').answer(200, { ...seen(newer), sent_at: mac(), pending: false, list: list([feature('b')]) });
      await settle();
      equal([state(), !!row('name-c')], [`마지막 확인 ${local(mac(), true)}`, true], 'late answer');
      equal(sources.length, streams, 'the open stream stays');
    },

    async 'a refresh without a stream connects at once, also during a wait and a status request'() {
      back();
      stream().emit('error');
      let before = sources.length;
      refresh();
      equal([sources.length, openStreams()], [before + 1, 1], 'during the wait');
      stream().emit('error');
      const late = status()[status().length - 1];
      before = sources.length;
      refresh();
      equal(sources.length, before + 1, 'during the status request');
      late.answer(403);
      await settle();
      equal([state().startsWith('연결 끊김 · '), openStreams()], [true, 1], 'the late status is ignored');
      live();
      advance(60000);
      equal([sources.length, openStreams()], [before + 1, 1], 'no leftover retry');
    },

    async 'a denied refresh or detail ends an open stream and a retry wait, a late one does not'() {
      const expand = () => {
        phone.toggle(row('name-a'), false);
        phone.toggle(row('name-a'), true);
      };
      // The refresh the scenario before left has run out of time.
      await settle();
      for (const [ask, path] of [[refresh, '/api/snapshot?fresh=1'], [expand, '/api/detail']]) {
        back();
        ask();
        last(path).answer(403);
        await settle();
        equal([state(), openStreams(), page.timers()], ['접근 거부됨', 0, 0], `${path}: open stream`);
        const before = sources.length;
        advance(600000);
        equal(sources.length, before, `${path}: no retry`);

        back();
        ask();
        const late = last(path);
        stream().emit('error');
        advance(2000);
        live();
        late.answer(403);
        await settle();
        equal([state(), openStreams()], [`마지막 확인 ${local(mac(), true)}`, 1], `${path}: earlier stream`);
      }
      // In a retry wait there is no newer stream, also for a request from before the loss.
      for (const asksFirst of [true, false]) {
        for (const [ask, path] of [[refresh, '/api/snapshot?fresh=1'], [expand, '/api/detail']]) {
          // A refresh in the wait would open a stream.
          if (!asksFirst && ask === refresh) continue;
          back();
          await settle();
          if (asksFirst) ask();
          stream().emit('error');
          if (!asksFirst) ask();
          const before = sources.length;
          last(path).answer(403);
          await settle();
          equal([state(), openStreams(), page.timers()], ['접근 거부됨', 0, 0], `${path}: retry wait`);
          advance(600000);
          equal(sources.length, before, `${path}: cancelled retry`);
        }
      }
    },

    async 'requests without an answer end after 15 seconds'() {
      back();
      show('hidden');
      show('visible');
      stream().emit('error');
      const asked = last('/api/snapshot');
      advance(14999);
      equal([asked.open, openStreams()], [true, 0], 'status request');
      advance(1);
      await settle();
      equal([asked.open, state().startsWith('연결 끊김 · ')], [false, true], 'a network error');
      reconnectsAfter(2, 'status request');
      live();

      refresh();
      phone.toggle(row('name-a'), true);
      advance(15000);
      await settle();
      equal([openRequests(), el('refresh').getAttribute('aria-busy'), openStreams()], [0, null, 1], 'refresh and detail');
      equal(phone.part(row('name-a'), 'detail').textContent.includes('불러오지 못했어요'), true, 'failed detail');
      refresh();
      equal(last('/api/snapshot?fresh=1').open, true, 'another refresh');
      phone.toggle(row('name-a'), false);
    },

    async 'an earlier observation never replaces a later one'() {
      back();
      await settle();
      advance(20000);
      const run = (name) => list([feature('a', { run: name })]);
      const answer = (at, more) => ({ ...seen(at), sent_at: mac(), pending: false, ...more });
      const first = mac(-11);
      const second = mac();
      const later = run('B');
      refresh();
      last('/api/snapshot?fresh=1').answer(200, answer(second, { list: later }));
      await settle();
      const node = row('name-a');
      phone.toggle(node, true);
      const kept = (what) => equal(
        [row('name-a') === node, node.open, state()], [true, true, `마지막 확인 ${local(second, true)}`], what);
      stream().emit('list', answer(first, { list: run('A') }));
      kept('late list');
      stream().emit('check', seen(first));
      kept('late check');
      for (const pending of [true, false]) {
        refresh();
        last('/api/snapshot?fresh=1').answer(200, answer(first, { pending, sent_at: first, list: run('A') }));
        await settle();
        kept(`late refresh, pending ${pending}`);
        equal(text(node, 'elapsed'), '01:00:00', 'clock');
      }
      refresh();
      last('/api/snapshot?fresh=1').answer(200, { id: '1/0', observed_at: null, sent_at: mac(), pending: true, list: null });
      await settle();
      kept('refresh without an observation');

      // Two answers about one observation that arrive in the wrong order.
      advance(7000);
      const sent = mac(-7);
      stream().emit('list', answer(second, { list: later }));
      equal(text(node, 'elapsed'), '01:00:07', 'clock of the later answer');
      refresh();
      last('/api/snapshot?fresh=1').answer(200, answer(second, { sent_at: sent, list: later }));
      await settle();
      equal(text(node, 'elapsed'), '01:00:07', 'clock after the earlier answer');

      // An event of the past still shows that the connection lives.
      advance(67000);
      stream().emit('check', seen(first));
      advance(9000);
      equal(openStreams(), 1, 'alive');
    },

    async 'the next run of the app wins over late answers of the one before in every order'() {
      const run = (name) => list([feature('a', { run: name })]);
      const answer = (id, name) => ({ id, observed_at: mac(), sent_at: mac(), pending: false, list: run(name) });
      const shows = (name, what) => {
        phone.toggle(row('name-a'), false);
        phone.toggle(row('name-a'), true);
        equal(last('/api/detail').path, `/api/detail?key=a&run=${name}`, what);
        phone.toggle(row('name-a'), false);
      };
      const freshAnswer = async (request, id, name) => {
        request.answer(200, answer(id, name));
        await settle();
      };
      const streamed = (id, name) => stream().emit('list', answer(id, name));
      const fresh = () => {
        refresh();
        return last('/api/snapshot?fresh=1');
      };
      // Whatever came before, the list of the app that runs is taken from a stream begun now.
      const decides = (id, name, before, what) => {
        equal([sources.length, openStreams()], [before + 1, 1], `${what}: a new stream`);
        stream().emit('open');
        streamed(id, name);
        shows(name, `${what}: decided`);
        streamed(id.replace(/\d+$/, '9'), `${name}-later`);
        shows(`${name}-later`, `${what}: goes on`);
        equal([sources.length, openStreams()], [before + 1, 1], `${what}: stays`);
      };
      // The start time says nothing: the clock may have gone back.
      let base = 100;
      for (const [older, newer] of [[1, 2], [2, 1]]) {
        const ids = () => {
          base += 10;
          return [base + older, base + newer];
        };
        // Brings the page to a list of `epoch` on an open stream.
        const on = async (epoch) => {
          show('hidden');
          show('visible');
          await settle();
          stream().emit('open');
          streamed(`${epoch}/1`, 'start');
          shows('start', 'start');
        };

        // The page has seen the older app: its stream is late.
        let [old, next] = ids();
        await on(old);
        let before = sources.length;
        await freshAnswer(fresh(), `${next}/1`, 'next');
        shows('next', 'refresh of the next app');
        equal(sources.length, before, 'no doubt about a request begun later');
        streamed(`${old}/8`, 'old');
        shows('next', 'late list');
        decides(`${next}/2`, 'next', before, 'late list');

        // A late check of it.
        [old, next] = ids();
        await on(old);
        before = sources.length;
        await freshAnswer(fresh(), `${next}/1`, 'next');
        stream().emit('check', { id: `${old}/8`, observed_at: mac(-50) });
        shows('next', 'late check');
        decides(`${next}/2`, 'next', before, 'late check');

        // Its answer to a request is late.
        [old, next] = ids();
        await on(old);
        const late = fresh();
        stream().emit('error');
        advance(2000);
        stream().emit('open');
        streamed(`${next}/1`, 'next');
        shows('next', 'stream of the next app');
        before = sources.length;
        await freshAnswer(late, `${old}/8`, 'old');
        shows('next', 'late answer');
        decides(`${next}/2`, 'next', before, 'late answer');

        // The same while the stream is lost: the retry decides.
        const lost = fresh();
        streamed(`${next}/20`, 'next');
        stream().emit('error');
        before = sources.length;
        await freshAnswer(lost, `${next}/3`, 'old');
        shows('next', 'late number');
        equal(sources.length, before, 'waits for the retry');
        advance(2000);
        live();
      }

      // The page never saw the older app before both answers were on their way: a stream and a request
      // begun while an app nobody hears of any more was shown.
      for (const [older, newer] of [[501, 502], [512, 511]]) {
        for (const first of ['refresh', 'stream']) {
          for (const late of ['old', 'next']) {
            back();
            await settle();
            stream().emit('error');
            advance(2000);
            const request = fresh();
            const [one, two] = late === 'old' ? [newer, older] : [older, newer];
            // The first answer is later than the app shown at the start.
            if (first === 'refresh') await freshAnswer(request, `${one}/1`, 'one');
            else streamed(`${one}/1`, 'one');
            shows('one', 'first answer');
            const before = sources.length;
            if (first === 'refresh') streamed(`${two}/1`, 'two');
            else await freshAnswer(request, `${two}/1`, 'two');
            shows('one', 'the second is in doubt');
            decides(`${newer}/2`, 'next', before, `${first} first, late ${late}`);
          }
        }
      }
    },

    async 'a toggle that arrives after the page was hidden asks nothing'() {
      back();
      await settle();
      const node = row('name-a');
      const before = asked('/api/detail').length;
      show('hidden');
      phone.toggle(node, true);
      equal([asked('/api/detail').length, openRequests(), page.timers()], [before, 0, 0], 'hidden');
      equal(phone.part(node, 'detail').textContent.includes('불러오지 못했어요'), true, 'says how to ask again');
      show('visible');
      live();
      phone.toggle(node, false);
      phone.toggle(node, true);
      equal(asked('/api/detail').length, before + 1, 'visible');

      send(list([]));
      const gone = asked('/api/detail').length;
      phone.toggle(node, true);
      equal(asked('/api/detail').length, gone, 'a row that left the list');
    },
  });
})();
