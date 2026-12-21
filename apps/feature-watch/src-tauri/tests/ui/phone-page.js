// Names the phone page for page.js and scripts what a browser gives it: the event stream, requests,
// visibility and a phone clock that moves with the timers of page.js.
globalThis.PAGE = {
  file: 'mobile/index.html',
  document: { visibilityState: 'visible', scrollingElement: { scrollTop: 0 } },
};

const phone = (() => {
  const START = Date.parse('2026-12-21T05:32:10Z');
  const sources = [];
  const requests = [];
  let skew = 0;
  // Run of the app that answers.
  let epoch = 1;
  Date.now = () => START + skew + page.now();

  globalThis.EventSource = class {
    constructor(path) {
      Object.assign(this, { path, readyState: 0, listeners: {}, closed: false });
      sources.push(this);
      if (sources.filter((s) => !s.closed).length > 1) throw new Error('a second open stream');
    }
    addEventListener(type, listener) { (this.listeners[type] ||= []).push(listener); }
    close() {
      this.closed = true;
      this.readyState = 2;
    }
    // The id of the data becomes the event id, as the server sends it.
    emit(type, { id = '', ...data } = {}) {
      if (type === 'open') this.readyState = 1;
      for (const listener of this.listeners[type] || []) listener({ type, lastEventId: id, data: JSON.stringify(data) });
    }
  };

  globalThis.AbortController = class {
    constructor() {
      const listeners = [];
      this.signal = { aborted: false, onAbort: (listener) => listeners.push(listener) };
      this.abort = () => {
        this.signal.aborted = true;
        for (const listener of listeners.splice(0)) listener();
      };
    }
  };

  globalThis.fetch = (path, { signal }) => new Promise((resolve, reject) => {
    const settle = (act) => (value) => {
      request.open = false;
      act(value);
    };
    const request = {
      path,
      open: true,
      answer: (status, body) => settle(resolve)({ status, ok: status === 200, json: async () => body }),
      fail: () => settle(reject)(new Error('network')),
    };
    signal.onAbort(request.fail);
    requests.push(request);
  });

  const iso = (ms) => new Date(ms).toISOString();
  const fire = (target, type) => { for (const listener of target.listeners[type] || []) listener({ type }); };

  return {
    sources,
    requests,
    // Time of the Mac, `seconds` from now.
    mac: (seconds = 0) => iso(START + page.now() + seconds * 1000),
    setSkew(ms) { skew = ms; },
    stream: () => sources[sources.length - 1],
    openStreams: () => sources.filter((s) => !s.closed).length,
    openRequests: () => requests.filter((r) => r.open).length,
    asked: (path) => requests.filter((r) => r.path.startsWith(path)),
    list(features = [], more = {}) {
      return { connected: true, notices: [], features, ...more };
    },
    feature(key, more = {}) {
      const { times, ...rest } = more;
      return {
        key, run: `run-${key}`, project: 'repo', name: `name-${key}`, category: 'RUNNING', label: '구현 중',
        status: 'RUNNING', stage: 'worker', code: null, attention: false, question: false, progress: null, finished: null,
        times: { run_started_at: phone.mac(-3600), state_since: phone.mac(-600), last_activity_at: phone.mac(-120), ...times },
        ...rest,
      };
    },
    // What places an answer about the observation at `at`; its number grows with the time.
    seen: (at, of = epoch) => ({ id: `${of}/${Date.parse(at)}`, observed_at: at }),
    restart(next) { epoch = next; },
    // A list event observed `age` seconds ago.
    send(list, age = 0) {
      phone.stream().emit('list', { ...phone.seen(phone.mac(-age)), sent_at: phone.mac(), list });
    },
    check(age = 0) { phone.stream().emit('check', phone.seen(phone.mac(-age))); },
    show(state) {
      document.visibilityState = state;
      fire(document, 'visibilitychange');
    },
    toggle(node, open) {
      node.open = open;
      fire(node, 'toggle');
    },
    state: () => page.el('state').textContent,
    // What the list shows, without the rows inside the recent group.
    top: () => page.el('list').children,
    row: (name) => page.all((n) => n.className.split(' ').includes('run') && phone.part(n, 'feature').textContent === name)[0],
    part(node, name) {
      for (const child of node.children) {
        if (child.className.split(' ').includes(name)) return child;
        const found = phone.part(child, name);
        if (found) return found;
      }
      return null;
    },
    text: (node, name) => phone.part(node, name).textContent,
  };
})();
