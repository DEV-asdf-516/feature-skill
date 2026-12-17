'use strict';
// Popover UI. Renders the snapshot, detail and log it receives; computes only the per-second clock
// and the event line. Dynamic text goes through textContent or attributes, never through HTML.
const { invoke } = window.__TAURI__.core;
const { listen } = window.__TAURI__.event;

const SVG = 'http://www.w3.org/2000/svg';
const el = (id) => document.getElementById(id);
const ICONS = {
  ANSWER_NEEDED: 'message-square-text', ERROR: 'triangle-alert', RUNNING: 'code-xml',
  NATIVE: 'hourglass', DOCS_WAIT: 'hourglass', STOPPED: 'hourglass',
  CHECK_NEEDED: 'file-question-mark', UNREADABLE: 'file-question-mark', FINISHED: 'list-checks',
};
const TONES = { ANSWER_NEEDED: 'attention', ERROR: 'problem' };
const HINTS = {
  PROJECT_PATH_MISSING: '경로를 찾을 수 없어요. 프로젝트 화면에서 다시 연결하세요',
  PROJECT_UNREADABLE: '경로를 읽을 수 없어요. 폴더 권한을 확인하세요',
  GIT_FAILED: 'git 작업 트리 목록을 읽지 못했어요',
};
const LOG_LINES = 400;

let snapshot = null;
const rows = new Map();
const notices = new Map();

function make(tag, cls, text) {
  const node = document.createElement(tag);
  if (cls) node.className = cls;
  if (text !== undefined) node.textContent = text;
  return node;
}

function icon(name, cls) {
  const svg = document.createElementNS(SVG, 'svg');
  svg.setAttribute('aria-hidden', 'true');
  if (cls) svg.setAttribute('class', cls);
  const use = document.createElementNS(SVG, 'use');
  use.setAttribute('href', '#i-' + name);
  svg.append(use);
  return svg;
}

const pad = (n) => String(n).padStart(2, '0');
const basename = (path) => String(path || '').split('/').filter(Boolean).pop() || '';
const millis = (text) => (text ? Date.parse(text) : NaN);
const secondsSince = (text) => (Date.now() - millis(text)) / 1000;

function clock(sec) {
  if (!Number.isFinite(sec) || sec < 0) return '확인 불가';
  const s = Math.floor(sec);
  return `${pad(Math.floor(s / 3600))}:${pad(Math.floor(s / 60) % 60)}:${pad(s % 60)}`;
}

function duration(sec) {
  const s = Math.max(0, Math.floor(sec));
  if (s < 60) return `${s}초`;
  if (s < 3600) return `${Math.floor(s / 60)}분`;
  if (s < 86400) {
    const m = Math.floor(s / 60) % 60;
    return m ? `${Math.floor(s / 3600)}시간 ${m}분` : `${Math.floor(s / 3600)}시간`;
  }
  return `${Math.floor(s / 86400)}일`;
}

function stamp(text) {
  const at = millis(text);
  if (!Number.isFinite(at)) return '확인 불가';
  const d = new Date(at);
  const hms = `${pad(d.getHours())}:${pad(d.getMinutes())}:${pad(d.getSeconds())}`;
  const today = new Date();
  const yesterday = new Date(today.getFullYear(), today.getMonth(), today.getDate() - 1);
  if (d.toDateString() === today.toDateString()) return hms;
  if (d.toDateString() === yesterday.toDateString()) return `어제 ${hms}`;
  return `${d.getMonth() + 1}월 ${d.getDate()}일 ${hms}`;
}

function featureName(f) {
  return f.feature_id || basename(f.worktree);
}

function projectName(f) {
  const project = snapshot && snapshot.projects.find((p) => p.id === f.project_id);
  return project ? basename(project.path) : '';
}

function totalText(f) {
  if (f.finished) return clock(f.times.total_elapsed_sec);
  return clock(secondsSince(f.times.run_started_at));
}

function eventText(f) {
  const t = f.times;
  const since = (text, phrase) => {
    const sec = secondsSince(text);
    return Number.isFinite(sec) ? phrase(duration(sec)) : '확인 불가';
  };
  if (f.finished) return `종료 ${stamp(f.finished.at)}`;
  switch (f.category) {
    case 'ANSWER_NEEDED': return since(t.state_since, (d) => `답변 대기 ${d}`);
    case 'ERROR': return since(t.state_since, (d) => `오류 발생 ${d} 전`);
    case 'NATIVE':
    case 'DOCS_WAIT':
    case 'STOPPED': return since(t.state_since, (d) => `${d}째 대기`);
    case 'UNREADABLE': return since(snapshot.observed_at, (d) => `최근 확인 ${d} 전`);
    default: return since(t.last_activity_at, (d) => `${d} 전 활동`);
  }
}

function codes(f) {
  return [f.status, f.stage, f.reason, f.native && f.native.state].filter(Boolean).join(' / ');
}

function costText(cost) {
  if (!cost || cost.status !== 'AGGREGATED') return { main: '미집계', note: '' };
  const money = (v) => `$${Number(v).toFixed(2)}`;
  const parts = [];
  if (cost.reported_cost_usd != null) parts.push(`자식 호출 ${money(cost.reported_cost_usd)} 보고`);
  if (cost.estimated_cost_usd != null) parts.push(`${money(cost.estimated_cost_usd)} 추정`);
  if (cost.cost_unknown_invocations) parts.push(`금액 미확인 ${cost.cost_unknown_invocations}건`);
  if (cost.usage_unobserved_invocations) parts.push(`사용량 미관측 ${cost.usage_unobserved_invocations}건`);
  const parent = cost.main_orchestrator && cost.main_orchestrator.estimated_cost_usd != null
    ? `부모 세션 ${money(cost.main_orchestrator.estimated_cost_usd)} 추정`
    : '부모 세션 미관측';
  const at = new Date(millis(cost.aggregated_at));
  const note = [parent];
  if (Number.isFinite(at.getTime())) note.push(`${pad(at.getHours())}:${pad(at.getMinutes())} 집계`);
  if (cost.stale) note.push('이후 호출 미포함');
  return { main: parts.length ? parts.join(' / ') : '금액 미관측', note: note.join(' / ') };
}

function createRow(key) {
  const node = make('details', 'run');
  const summary = make('summary', 'summary');
  const kind = make('span', 'kind');
  const text = make('span');
  const mainlabel = make('span', 'mainlabel');
  const feature = make('span', 'feature');
  const project = make('span', 'project');
  const reason = make('span', 'reason');
  const times = make('span', 'times');
  const elapsed = make('span', 'elapsed');
  const event = make('span', 'event');
  mainlabel.append(feature, project);
  text.append(mainlabel, reason);
  times.append(elapsed, event);
  summary.append(kind, text, times, icon('chevron-right', 'arrow'));

  const dl = make('dl');
  const field = (label) => {
    const dd = make('dd');
    dl.append(make('dt', '', label), dd);
    return dd;
  };
  const where = make('span', 'path');
  const branch = make('span', 'path');
  field('작업 위치').append(where);
  field('브랜치').append(branch);
  const started = field('시작 시각');
  const stateSince = field('상태 변경');
  const last = field('마지막 활동');
  const runtime = field('런타임');
  const basis = field('상태 근거');
  const basisText = make('span');
  const basisNote = make('span', 'note');
  basis.append(basisText, basisNote);
  const cost = field('비용');
  const costMain = make('span', '', '확인 중');
  const costNote = make('span', 'note');
  cost.append(costMain, costNote);
  const log = make('details', 'log');
  const pre = make('pre');
  log.append(make('summary', '', '최근 로그'), pre);
  const detail = make('div', 'detail');
  detail.append(dl, log);
  node.append(summary, detail);

  const row = {
    node, summary, kind, feature, project, reason, elapsed, event, where, branch, started, stateSince,
    last, runtime, basisText, basisNote, costMain, costNote, log, pre, category: null, lastGood: null,
  };
  node.addEventListener('toggle', () => { if (node.open) loadDetail(key); });
  log.addEventListener('toggle', () => { if (log.open) readLog(key); });
  return row;
}

function updateRow(row, f) {
  row.f = f;
  row.node.className = 'run ' + (TONES[f.category] || '');
  if (row.category !== f.category) {
    row.kind.replaceChildren(icon(ICONS[f.category] || 'file-question-mark'));
    row.category = f.category;
  }
  const name = featureName(f);
  if (row.feature.dataset.full !== name) {
    row.feature.dataset.full = name;
    row.feature.textContent = name;
  }
  row.project.textContent = projectName(f);
  row.reason.textContent = f.label;
  row.where.textContent = f.worktree;
  row.branch.textContent = f.branch || '확인 불가';
  row.started.textContent = stamp(f.times.run_started_at);
  row.stateSince.textContent = stamp(f.times.state_since);
  row.last.textContent = stamp(f.times.last_activity_at);
  row.runtime.textContent = f.runtime ? f.runtime.commit.slice(0, 7) : '확인 불가';
  row.basisText.textContent = f.label;
  renderBasisNote(row);
  tickRow(row);
}

function renderBasisNote(row) {
  const extra = row.f.category === 'UNREADABLE'
    ? `마지막 정상 관측 ${row.lastGood ? stamp(row.lastGood) : '없음'}`
    : '';
  row.basisNote.textContent = [codes(row.f), extra].filter(Boolean).join(' / ');
}

function tickRow(row) {
  const f = row.f;
  const total = totalText(f);
  row.elapsed.textContent = total;
  row.elapsed.setAttribute('aria-label', `총 경과 ${total}`);
  const event = eventText(f);
  row.event.textContent = event;
  row.summary.setAttribute('aria-label',
    [featureName(f), projectName(f), f.label, `총 경과 ${total}`, event].filter(Boolean).join(', '));
}

function loadDetail(key) {
  invoke('get_detail', { key }).then((detail) => {
    const row = rows.get(key);
    if (!row) return;
    const cost = costText(detail.cost);
    row.costMain.textContent = cost.main;
    row.costNote.textContent = cost.note;
    row.lastGood = detail.last_good_at;
    renderBasisNote(row);
  }).catch(() => {});
}

function readLog(key) {
  invoke('read_log', { key }).then((chunk) => {
    const row = rows.get(key);
    if (!row) return;
    if (!chunk) {
      row.pre.textContent = '로그가 없습니다';
      return;
    }
    const text = chunk.reset ? chunk.text : row.pre.textContent + chunk.text;
    const lines = text.split('\n');
    row.pre.textContent = lines.length > LOG_LINES ? lines.slice(-LOG_LINES).join('\n') : text;
  }).catch(() => {});
}

function blank(name, title, body, add) {
  const node = make('div', 'blank');
  node.append(icon(name), make('h2', '', title), make('p', '', body));
  if (add) {
    const button = make('button', 'secondary', '프로젝트 추가');
    button.type = 'button';
    button.dataset.add = '';
    node.append(button);
  }
  return node;
}

const blankNew = blank('folder-plus', '프로젝트를 연결하세요', '원본 저장소를 선택하면 실행 중인 피처를 찾습니다.', true);
const blankEmpty = blank('monitor-check', '진행 중인 피처가 없습니다', '등록한 프로젝트에서 피처를 시작하면 여기에 표시됩니다.', false);
const recent = make('details', 'recent');
const recentRows = make('div', 'rows');
recent.append(make('summary', '', '최근 종료'), recentRows);

function noticeFor(project) {
  const diagnostic = project.diagnostics[0];
  let node = notices.get(project.id);
  if (!node) {
    node = make('div', 'notice');
    node.append(icon('triangle-alert'), make('span'));
    notices.set(project.id, node);
  }
  node.lastChild.textContent = `${basename(project.path)}: ${HINTS[diagnostic.code] || '프로젝트 상태를 확인할 수 없어요'}`;
  return node;
}

// Moves nodes only when the order changed, so focus, expansion and scroll survive refreshes.
function place(parent, nodes) {
  const current = Array.from(parent.children);
  if (current.length === nodes.length && current.every((n, i) => n === nodes[i])) return;
  parent.replaceChildren(...nodes);
}

function finite(text) {
  const at = millis(text);
  return Number.isFinite(at) ? at : Infinity;
}

function render(next) {
  if (!next) return;
  snapshot = next;
  const order = new Map(snapshot.projects.map((p, i) => [p.id, i]));
  const stable = (a, b) => (order.get(a.project_id) ?? Infinity) - (order.get(b.project_id) ?? Infinity)
    || finite(a.times.run_started_at) - finite(b.times.run_started_at)
    || a.key.localeCompare(b.key);
  const features = snapshot.features;
  const attention = features.filter((f) => f.attention)
    .sort((a, b) => finite(a.times.state_since) - finite(b.times.state_since) || stable(a, b));
  const active = features.filter((f) => !f.attention && f.category !== 'FINISHED').sort(stable);
  const finished = features.filter((f) => f.category === 'FINISHED').sort(stable);

  const seen = new Set(features.map((f) => f.key));
  for (const key of rows.keys()) if (!seen.has(key)) rows.delete(key);
  const rowOf = (f) => {
    let row = rows.get(f.key);
    if (!row) {
      row = createRow(f.key);
      rows.set(f.key, row);
    }
    updateRow(row, f);
    if (row.node.open) loadDetail(f.key);
    if (row.node.open && row.log.open) readLog(f.key);
    return row.node;
  };

  const registered = snapshot.projects.filter((p) => p.status === 'ACTIVE');
  const broken = registered.filter((p) => p.diagnostics.length);
  const shown = [];
  if (!registered.length && !features.length) {
    shown.push(blankNew);
  } else {
    shown.push(...broken.map(noticeFor));
    shown.push(...attention.map(rowOf), ...active.map(rowOf));
    if (!attention.length && !active.length) shown.push(blankEmpty);
    if (finished.length) {
      place(recentRows, finished.map(rowOf));
      shown.push(recent);
    }
  }
  place(el('list'), shown);
  const at = new Date(millis(snapshot.observed_at));
  el('asOf').textContent = Number.isFinite(at.getTime()) ? `${pad(at.getHours())}:${pad(at.getMinutes())} 기준` : '';
  fitNames();
  if (!el('projects').hidden) renderProjects(snapshot.projects);
}

// Middle truncation that keeps the tail, as fitNames in the design reference.
function fitNames() {
  for (const row of rows.values()) {
    const n = row.feature;
    if (!n.isConnected) continue;
    const raw = Array.from(n.dataset.full || '');
    n.textContent = raw.join('');
    n.setAttribute('aria-label', raw.join(''));
    const max = n.parentNode.clientWidth - 4 - (n.nextElementSibling.offsetWidth + 11);
    if (max <= 0) continue;
    const range = document.createRange();
    const measure = () => { range.selectNodeContents(n); return range.getBoundingClientRect().width; };
    for (let size = raw.length - 1; size >= 4 && measure() > max; size--) {
      const tail = Math.min(8, Math.ceil(size * 0.46));
      n.textContent = raw.slice(0, size - tail).join('') + '…' + raw.slice(-tail).join('');
    }
  }
}

function renderProjects(projects) {
  const box = el('projects');
  const nodes = [];
  const active = projects.filter((p) => p.status === 'ACTIVE');
  if (!active.length) nodes.push(make('p', 'folder', '연결한 프로젝트가 없습니다.'));
  for (const p of active) {
    const item = make('div', 'folder', basename(p.path));
    item.append(make('span', 'path', p.path));
    if (p.diagnostics.length) item.append(make('span', 'note', HINTS[p.diagnostics[0].code] || '프로젝트 상태를 확인할 수 없어요'));
    const button = make('button', 'secondary', '연결 해제');
    button.type = 'button';
    button.setAttribute('aria-label', `${basename(p.path)} 연결 해제`);
    button.addEventListener('click', () => {
      invoke('disconnect_project', { id: p.id }).then(refresh).catch(() => {});
    });
    item.append(button);
    nodes.push(item);
  }
  const add = make('button', 'secondary', '프로젝트 추가');
  add.type = 'button';
  add.dataset.add = '';
  nodes.push(add);
  box.replaceChildren(...nodes);
}

function setProjects(on) {
  el('projects').hidden = !on;
  el('list').hidden = on;
  el('projectLabel').textContent = on ? '피처 목록' : '프로젝트';
  el('projectButton').setAttribute('aria-expanded', String(on));
  if (on) invoke('list_projects').then(renderProjects).catch(() => {});
  else fitNames();
}

function refresh() {
  return invoke('get_snapshot').then(render);
}

el('projectButton').addEventListener('click', () => setProjects(el('projects').hidden));
document.addEventListener('click', (event) => {
  if (!event.target.closest('[data-add]')) return;
  invoke('add_project').then(refresh).catch(() => {});
});
document.addEventListener('keydown', (event) => {
  if (event.key !== 'Escape') return;
  if (!el('projects').hidden) {
    setProjects(false);
    el('projectButton').focus();
  } else {
    invoke('hide_popover');
  }
});
window.addEventListener('resize', fitNames);
listen('snapshot', (event) => render(event.payload));
setInterval(() => { for (const row of rows.values()) if (row.f) tickRow(row); }, 1000);
refresh();
if (document.fonts) document.fonts.ready.then(fitNames);
