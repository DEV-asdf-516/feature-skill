'use strict';
// Phone page on top of shared.js. Shows the list the Mac sends and asks for a detail only when a row
// is expanded. Dynamic text goes through textContent or attributes, never through HTML.
const RETRY_SECONDS = [2, 4, 8, 16, 32, 60];
const SILENCE_MS = 75000;
const DELAYED_SECONDS = 150;
// Longer than the 8 seconds the Mac waits for a new observation.
const ANSWER_MS = 15000;
// The phone has no project screen.
const PHONE_HINTS = { ...HINTS, PROJECT_PATH_MISSING: '경로를 찾을 수 없어요. 맥에서 다시 연결하세요' };
const DETAIL_FAILED = '불러오지 못했어요. 닫았다가 다시 펼쳐 주세요.';

const el = (id) => document.getElementById(id);
const rows = new Map();
let observedAt = null;
// Run of the app and number of the observation shown; null before the first.
let shown = null;
// When the answer the clock was set by was sent; null for a new observation.
let clockAt = null;
// A refresh could not replace the observation shown.
let pending = false;

// The one owner of the stream, the timers and the requests; end() stops them all.
const connection = {
  link: 'CONNECTED',
  source: null,
  silence: 0,
  retry: 0,
  clock: 0,
  requests: new Set(),
  refreshing: false,
  failures: 0,
  // Changes with every new stream, the end and a denial, so that a late answer is recognised. A lost
  // stream keeps it until the next one.
  attempt: 0,

  start() {
    this.end();
    // No earlier answer is left, and the clock of the phone may have changed meanwhile.
    clockAt = null;
    this.connect();
  },

  end() {
    this.attempt++;
    this.closeStream();
    this.stopClock();
    for (const { abort, limit } of this.requests) {
      clearTimeout(limit);
      abort.abort();
    }
  },

  closeStream() {
    this.source?.close();
    this.source = null;
    clearTimeout(this.silence);
    clearTimeout(this.retry);
  },

  stopClock() {
    clearInterval(this.clock);
    this.clock = 0;
  },

  connect() {
    this.attempt++;
    this.closeStream();
    const source = new EventSource('/api/events');
    let opened = false;
    const known = shown?.epoch;
    const on = (type, act) => source.addEventListener(type, (event) => {
      if (this.source === source) act(event);
    });
    const onAnswer = (type, act) => on(type, (event) => {
      const answer = { ...JSON.parse(event.data), id: event.lastEventId };
      if (unclear(answer, known)) {
        this.connect();
        return;
      }
      this.received();
      act(answer);
    });
    on('open', () => { opened = true; });
    onAnswer('list', (answer) => {
      if (accept(answer)) show(answer);
      renderState();
    });
    onAnswer('check', (answer) => {
      accept(answer);
      tick();
    });
    // Closed here, because the browser would reconnect on its own.
    on('error', () => {
      this.lose();
      if (opened) this.retryLater();
      else this.askStatus();
    });
    this.source = source;
    this.awaitEvent();
  },

  awaitEvent() {
    clearTimeout(this.silence);
    this.silence = setTimeout(() => {
      this.lose();
      this.retryLater();
    }, SILENCE_MS);
  },

  received() {
    this.link = 'CONNECTED';
    this.failures = 0;
    this.awaitEvent();
    if (!this.clock) this.clock = setInterval(tick, 1000);
  },

  lose() {
    this.closeStream();
    this.stopClock();
    this.link = 'LOST';
    renderState();
  },

  retryLater() {
    const seconds = RETRY_SECONDS[Math.min(this.failures, RETRY_SECONDS.length - 1)];
    this.failures++;
    this.retry = setTimeout(() => this.connect(), seconds * 1000);
  },

  // An EventSource does not tell why it failed.
  async askStatus() {
    const { attempt } = this;
    try {
      await this.request('/api/snapshot');
    } catch {
      // Without an answer in time it is a network error.
    }
    // A denial has changed the attempt.
    if (attempt === this.attempt) this.retryLater();
  },

  deny() {
    this.attempt++;
    this.closeStream();
    this.stopClock();
    this.link = 'DENIED';
    renderState();
  },

  // The content of a good answer, otherwise null. Fails without a complete answer in time.
  async request(path) {
    const { attempt } = this;
    const abort = new AbortController();
    const open = { abort, limit: setTimeout(() => abort.abort(), ANSWER_MS) };
    this.requests.add(open);
    try {
      const response = await fetch(path, { signal: abort.signal });
      // A denial of an earlier stream says nothing about the current one.
      if (response.status === 403 && attempt === this.attempt) this.deny();
      return response.ok ? await response.json() : null;
    } finally {
      clearTimeout(open.limit);
      this.requests.delete(open);
    }
  },

  async refresh() {
    if (!this.source) this.connect();
    if (this.refreshing) return;
    this.refreshing = true;
    const known = shown?.epoch;
    el('refresh').setAttribute('aria-busy', 'true');
    try {
      const answer = await this.request('/api/snapshot?fresh=1');
      if (!answer) return;
      if (!unclear(answer, known)) refreshed(answer);
      else if (this.source) this.connect();
    } catch {
      // The last observation stays.
    } finally {
      this.refreshing = false;
      el('refresh').removeAttribute('aria-busy');
    }
  },
};

// Times are measured with the clock of the Mac.
function setClock({ sent_at: sentAt }) {
  // Of two answers about one observation the one sent first may arrive last.
  if (millis(sentAt) <= millis(clockAt)) return;
  clockAt = sentAt;
  clockOffset = millis(sentAt) - Date.now();
}

function placeOf({ id }) {
  const [epoch, number] = id.split('/');
  return { epoch, number: Number(number) };
}

// The runs of the app have no order of their own. An answer of another run than the one shown is later
// when that one was `known` before the stream or request began. Otherwise either may be the earlier
// one, and a new stream, which begins now, decides.
function unclear(answer, known) {
  return shown !== null && placeOf(answer).epoch !== shown.epoch && known !== shown.epoch;
}

// Whether the answer is about an earlier observation of the same run than the one shown.
function outdated(answer) {
  const { epoch, number } = placeOf(answer);
  return epoch === shown?.epoch && number < shown.number;
}

// Takes over the observation of an answer unless a later one is shown.
function accept(answer) {
  if (outdated(answer)) return false;
  const place = placeOf(answer);
  if (place.epoch !== shown?.epoch || place.number !== shown.number) {
    pending = false;
    clockAt = null;
  }
  shown = place;
  observedAt = answer.observed_at;
  return true;
}

function refreshed(answer) {
  // Without an observation there is nothing to show.
  const taken = answer.observed_at ? accept(answer) : !outdated(answer);
  if (!taken) return;
  if (answer.observed_at) show(answer);
  if (answer.pending) pending = true;
  renderState();
}

function show(answer) {
  setClock(answer);
  renderList(answer.list);
}

function tick() {
  for (const row of rows.values()) tickRow(row);
  renderState();
}

function renderState() {
  const delayed = pending || secondsSince(observedAt) > DELAYED_SECONDS;
  const at = new Date(millis(observedAt));
  const minutes = observedAt && `${pad(at.getHours())}:${pad(at.getMinutes())}`;
  let text = minutes ? `마지막 확인 ${minutes}:${pad(at.getSeconds())}` : '마지막 확인 없음';
  let tone = '';
  if (connection.link === 'DENIED') {
    text = '접근 거부됨';
    tone = 'lost';
  } else if (connection.link === 'LOST') {
    text = minutes ? `연결 끊김 · ${minutes} 기준` : '연결 끊김';
    tone = 'lost';
  } else if (delayed) {
    text = minutes ? `갱신 지연 · ${minutes} 기준` : '갱신 지연';
    tone = 'delayed';
  }
  setText(el('state'), text);
  el('state').className = tone;
}

// The list row in the form the shared functions read. The list has no elapsed seconds.
function featureOf(row) {
  const { finished, times } = row;
  const total = finished ? (millis(finished.at) - millis(times.run_started_at)) / 1000 : null;
  return { ...row, feature_id: row.name, times: { ...times, total_elapsed_sec: total } };
}

function createRow({ key, run }) {
  const expands = run !== null;
  const node = make(expands ? 'details' : 'div', 'run');
  const summary = make(expands ? 'summary' : 'div', 'summary');
  const kind = make('span', 'kind');
  const text = make('span');
  const mainlabel = make('span', 'mainlabel');
  const feature = make('span', 'feature');
  const project = make('span', 'project');
  const reason = make('span', 'reason');
  const question = make('span', 'question', '답변 필요');
  const times = make('span', 'times');
  const elapsed = make('span', 'elapsed');
  const event = make('span', 'event');
  mainlabel.append(feature, project);
  text.append(mainlabel, reason, question);
  times.append(elapsed, event);
  summary.append(kind, text, times);
  node.append(summary);
  const row = { node, summary, kind, feature, project, reason, question, elapsed, event, category: null };
  if (!expands) {
    summary.setAttribute('role', 'group');
    return row;
  }

  summary.append(icon('chevron-right', 'arrow'));
  const dl = make('dl');
  const field = (label) => {
    const name = make('dt', '', label);
    const value = make('dd');
    dl.append(name, value);
    return { name, value };
  };
  row.last = field('마지막 활동').value;
  row.costMain = make('span');
  row.costNote = make('span', 'note');
  field('비용').value.append(row.costMain, row.costNote);
  row.history = field('최근 기록');
  row.stages = make('div', 'stages');
  const detail = make('div', 'detail');
  detail.append(dl);
  node.append(row.stages, detail);
  showDetail(row, '확인 중');
  node.addEventListener('toggle', () => {
    if (node.open) loadDetail(row, key, run);
    else row.asked = null;
  });
  return row;
}

function updateRow(row, f) {
  row.f = f;
  const asked = f.question && !TONES[f.category];
  row.node.className = 'run ' + (asked ? 'attention' : TONES[f.category] || '');
  if (row.category !== f.category) {
    row.kind.replaceChildren(icon(ICONS[f.category] || 'file-question-mark'));
    row.category = f.category;
  }
  setText(row.feature, featureName(f));
  setText(row.project, f.project || '');
  setText(row.reason, f.label);
  row.question.hidden = !asked;
  if (row.stages) updateStages(row, f);
  tickRow(row);
}

function tickRow(row) {
  const { f } = row;
  const total = totalText(f);
  const event = eventText(f, observedAt);
  setText(row.elapsed, total);
  setText(row.event, event);
  if (row.last) setText(row.last, stamp(f.times.last_activity_at));
  const question = row.question.hidden ? '' : '답변 필요';
  row.summary.setAttribute('aria-label',
    [featureName(f), f.project, f.label, question, `총 경과 ${total}`, event].filter(Boolean).join(', '));
}

function showDetail(row, costMain, costNote = '', history = null) {
  setText(row.costMain, costMain);
  setText(row.costNote, costNote);
  row.history.name.hidden = !history;
  row.history.value.hidden = !history;
  row.history.value.replaceChildren(...(history || []));
}

function historyNodes(history) {
  if (!history) return [make('span', '', '기록을 읽을 수 없어요')];
  if (!history.length) return [make('span', '', '기록 없음')];
  const list = make('ol', 'history');
  for (const { at, stage, status } of history) {
    const entry = make('li');
    const name = STAGES.get(stage) || EXTRA_STAGES.get(stage) || stage || '확인 불가';
    entry.append(make('span', '', stamp(at)), make('span', '', name), make('span', '', status || '확인 불가'));
    list.append(entry);
  }
  return [list];
}

async function loadDetail(row, key, run) {
  // The toggle event comes later than the toggle; the page may be hidden or the row gone by then.
  if (document.visibilityState !== 'visible' || !row.node.isConnected) {
    row.asked = null;
    showDetail(row, DETAIL_FAILED);
    return;
  }
  const asked = {};
  row.asked = asked;
  showDetail(row, '확인 중');
  let detail = null;
  try {
    const query = `key=${encodeURIComponent(key)}&run=${encodeURIComponent(run)}`;
    detail = await connection.request(`/api/detail?${query}`);
  } catch {
    // Shown below like a refused detail.
  }
  // The row was closed or replaced by another run.
  if (row.asked !== asked || !row.node.isConnected) return;
  if (detail?.key !== key || detail?.run !== run) {
    showDetail(row, DETAIL_FAILED);
    return;
  }
  const cost = costText(detail.cost);
  showDetail(row, cost.main, cost.note, historyNodes(detail.history));
}

const blankEmpty = make('div', 'blank');
const blankBody = make('p');
blankEmpty.append(icon('monitor-check'), make('h2', '', '진행 중인 피처가 없습니다'), blankBody);
const recent = make('details', 'recent');
const recentRows = make('div', 'rows');
recent.append(make('summary', '', '최근 종료'), recentRows);

function noticeOf({ project, code }) {
  const node = make('div', 'notice');
  const hint = PHONE_HINTS[code] || '프로젝트 상태를 확인할 수 없어요';
  node.append(icon('triangle-alert'), make('span', '', `${project}: ${hint}`));
  return node;
}

// The list arrives in the stable order of the popover.
function renderList(list) {
  const features = list.features.map(featureOf);
  const attention = features.filter((f) => f.attention)
    .sort((a, b) => finite(a.times.state_since) - finite(b.times.state_since) || 0);
  const active = features.filter((f) => !f.attention && f.category !== 'FINISHED');
  const finished = features.filter((f) => !f.attention && f.category === 'FINISHED');

  // Another run at the same path is another row.
  const idOf = (f) => `${f.key}/${f.run ?? ''}`;
  const seen = new Set(features.map(idOf));
  for (const id of rows.keys()) if (!seen.has(id)) rows.delete(id);
  const rowOf = (f) => {
    const id = idOf(f);
    if (!rows.has(id)) rows.set(id, createRow(f));
    const row = rows.get(id);
    updateRow(row, f);
    return row.node;
  };

  const shown = [...list.notices.map(noticeOf), ...attention.map(rowOf), ...active.map(rowOf)];
  if (!attention.length && !active.length) {
    setText(blankBody, list.connected
      ? '등록한 프로젝트에서 피처를 시작하면 여기에 표시됩니다.'
      : '맥의 Feature Watch에서 프로젝트를 연결하면 여기에 표시됩니다.');
    shown.push(blankEmpty);
  }
  const { activeElement: focused, scrollingElement: view } = document;
  const top = view.scrollTop;
  if (finished.length) {
    place(recentRows, finished.map(rowOf));
    shown.push(recent);
  }
  place(el('list'), shown);
  // Moving a row takes its focus, and a shorter list in between can move the document.
  if (focused && document.activeElement !== focused && el('list').contains(focused)) {
    focused.focus({ preventScroll: true });
  }
  if (view.scrollTop !== top) view.scrollTop = top;
}

el('refresh').addEventListener('click', () => connection.refresh());
document.addEventListener('visibilitychange', () => {
  if (document.visibilityState === 'visible') connection.start();
  else connection.end();
});
if (document.visibilityState === 'visible') connection.start();
