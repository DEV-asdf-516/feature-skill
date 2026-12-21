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
const ADD_ERRORS = new Map([
  ['PICKER_OPEN_FAILED', '폴더 선택 창을 열지 못했어요. 다시 시도해 주세요.'],
  ['NOT_GIT_REPOSITORY', 'Git 저장소를 찾지 못했어요. 원본 저장소 폴더를 선택해 주세요.'],
  ['PROJECT_SAVE_FAILED', '연결 정보를 저장하지 못했어요. 저장 위치의 쓰기 권한을 확인해 주세요.'],
  ['PROJECT_ADD_FAILED', '프로젝트를 추가하지 못했어요. 잠시 후 다시 시도해 주세요.'],
  ['PROJECT_PATH_MISSING', '선택한 폴더를 찾지 못했어요. 폴더 위치를 확인하고 다시 선택해 주세요.'],
  ['PROJECT_UNREADABLE', '선택한 폴더를 읽지 못했어요. 폴더 권한을 확인해 주세요.'],
]);
const REFRESH_FAILED = '[PROJECT_REFRESH_FAILED] 프로젝트는 연결됐어요. 목록을 다시 불러와 주세요.';
const ADD_NOTICES = {
  ADDED: '프로젝트를 연결했어요.',
  REACTIVATED: '프로젝트를 다시 연결했어요.',
  REFRESHED: '이미 연결된 프로젝트예요. 연결 정보를 새로 고쳤어요.',
};
const NOTICE_MS = 5000;
const LOG_LINES = 400;

let snapshot = null;
const rows = new Map();
const notices = new Map();
const addButtons = [];
let busy = false;
let changes = Promise.resolve();
let toastTimer;
// The add the list has not shown yet; PROJECT_REFRESH_FAILED and its retry are about it.
let unlisted = null;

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

// Only the runner's default branch name (FEATURE_BRANCH_PREFIX feature/ + id) says nothing beyond the id.
function shownBranch(f) {
  if (!f.branch || !f.feature_id) return f.branch || '';
  return f.branch === f.feature_id || f.branch === `feature/${f.feature_id}` ? '' : f.branch;
}

function setText(node, text) {
  if (node.textContent !== text) node.textContent = text;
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
  // A summed 0 is shown only when a call carried that amount; a summary without the count shows only a positive sum.
  const observed = (v, calls) => v != null && (calls == null ? Number(v) > 0 : Number(calls) > 0);
  if (observed(cost.reported_cost_usd, cost.reported_observed_invocations)) parts.push(`자식 호출 ${money(cost.reported_cost_usd)} 보고`);
  if (observed(cost.estimated_cost_usd, cost.estimated_observed_invocations)) parts.push(`${money(cost.estimated_cost_usd)} 추정`);
  if (cost.incomplete_invocations) {
    const partial = Number(cost.partial_cost_invocations || 0);
    const missing = Number(cost.incomplete_invocations) - partial;
    if (partial > 0) parts.push('부분 집계 ' + partial + '건');
    if (missing > 0) parts.push('미집계 ' + missing + '건');
  } else if (cost.cost_unknown_invocations) parts.push(`금액 미확인 ${cost.cost_unknown_invocations}건`);
  if (cost.incomplete_invocations == null && cost.usage_unobserved_invocations) parts.push(`사용량 미관측 ${cost.usage_unobserved_invocations}건`);
  const main = cost.main_orchestrator;
  const parentObserved = main && ['observed', 'partial'].includes(main.status);
  const parentPartial = parentObserved && (main.status === 'partial' || Number(main.cost_unknown_requests) > 0);
  const parent = parentObserved
    ? observed(main.estimated_cost_usd, main.estimated_observed_requests)
      ? `부모 세션 ${money(main.estimated_cost_usd)} 추정${parentPartial ? ' (부분 집계)' : ''}`
      : '부모 세션 금액 미확인'
    : '부모 세션 미관측';
  const at = new Date(millis(cost.aggregated_at));
  const note = [parent];
  if (Number.isFinite(at.getTime())) note.push(`${pad(at.getHours())}:${pad(at.getMinutes())} 집계`);
  if (cost.stale) note.push('이후 호출 미포함');
  return { main: parts.length ? parts.join(' / ') : '금액 미관측', note: note.join(' / ') };
}

// Stage order is a guide. The snapshot does not attest that earlier stages passed.
const STAGES = new Map([
  ['design', '설계'], ['impl', '구현 계약'], ['worker', '구현'], ['review', '리뷰'], ['verify', '최종 검증'],
]);
const EXTRA_STAGES = new Map([['preflight', '시작 준비'], ['doc-gap', '계약 보완']]);

function updateStages(row, f) {
  const stage = f.finished || f.category === 'FINISHED' || f.category === 'UNREADABLE' ? null : f.stage;
  const current = STAGES.get(stage);
  const label = current || EXTRA_STAGES.get(stage);
  const p = f.progress;
  const units = label && p && Number.isSafeInteger(p.total) && Number.isSafeInteger(p.done)
    && p.total > 0 && p.done >= 0 && p.done <= p.total;
  const key = [label || '', units ? p.done : '', units ? p.total : ''].join('/');
  // Keep the expanded row stable across periodic snapshots.
  if (row.stages.dataset.key === key) return;
  row.stages.dataset.key = key;
  row.stages.hidden = !label;
  row.stages.replaceChildren();
  if (!label) return;

  const heading = make('div', 'stage-heading');
  heading.append(make('span', '', '진행 단계'));
  if (units) {
    const count = make('span', 'unit-count');
    const meter = make('progress');
    meter.max = p.total;
    meter.value = p.done;
    meter.setAttribute('aria-hidden', 'true');
    count.append(meter, make('span', '', `구현 유닛 ${p.done}/${p.total} 완료`));
    heading.append(count);
  }
  row.stages.append(heading);
  if (!current) {
    row.stages.append(make('strong', 'stage-extra', label));
    return;
  }
  const list = make('ol', 'stage-list');
  list.setAttribute('aria-label', '진행 단계');
  let i = 0;
  for (const [id, name] of STAGES) {
    const step = make('li');
    const number = make('span', 'stage-number', String(++i));
    number.setAttribute('aria-hidden', 'true');
    step.append(number, make('span', '', name));
    if (stage === id) step.setAttribute('aria-current', 'step');
    list.append(step);
  }
  row.stages.append(list);
}

function createRow(key) {
  const node = make('details', 'run');
  const summary = make('summary', 'summary');
  const kind = make('span', 'kind');
  const text = make('span');
  const mainlabel = make('span', 'mainlabel');
  const feature = make('span', 'feature');
  const project = make('span', 'project');
  const shown = make('span', 'project');
  const reason = make('span', 'reason');
  const times = make('span', 'times');
  const elapsed = make('span', 'elapsed');
  const event = make('span', 'event');
  mainlabel.append(feature, project, shown);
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
  const stages = make('div', 'stages');
  node.append(summary, stages, detail);

  const row = {
    node, summary, stages, kind, feature, project, shown, reason, elapsed, event, where, branch, started, stateSince,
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
  setText(row.project, projectName(f));
  setText(row.shown, shownBranch(f));
  row.shown.hidden = !row.shown.textContent;
  setText(row.reason, f.label);
  updateStages(row, f);
  setText(row.where, f.worktree);
  setText(row.branch, f.branch || '확인 불가');
  setText(row.started, stamp(f.times.run_started_at));
  setText(row.stateSince, stamp(f.times.state_since));
  setText(row.last, stamp(f.times.last_activity_at));
  setText(row.runtime, f.runtime ? f.runtime.commit.slice(0, 7) : '확인 불가');
  setText(row.basisText, f.label);
  renderBasisNote(row);
  tickRow(row);
}

function renderBasisNote(row) {
  const extra = row.f.category === 'UNREADABLE'
    ? `마지막 정상 관측 ${row.lastGood ? stamp(row.lastGood) : '없음'}`
    : '';
  setText(row.basisNote, [codes(row.f), extra].filter(Boolean).join(' / '));
}

function tickRow(row) {
  const f = row.f;
  const total = totalText(f);
  setText(row.elapsed, total);
  row.elapsed.setAttribute('aria-label', `총 경과 ${total}`);
  const event = eventText(f);
  setText(row.event, event);
  row.summary.setAttribute('aria-label',
    [featureName(f), projectName(f), shownBranch(f), f.label, `총 경과 ${total}`, event].filter(Boolean).join(', '));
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
    node.append(projectAddButton());
  }
  return node;
}

function unconnected() {
  const area = blank('folder-plus', '', '', true);
  describeConnect(area, 0);
  return area;
}

function describeConnect(area, count) {
  setText(area.querySelector('h2'), count ? `연결된 프로젝트 ${count}개` : '프로젝트를 연결하세요');
  setText(area.querySelector('p'), count
    ? '다른 원본 저장소를 선택해 프로젝트를 추가할 수 있습니다.'
    : '원본 저장소를 선택하면 실행 중인 피처를 찾습니다.');
}

const blankNew = unconnected();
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

// Avoid detaching rows when their order has not changed.
function place(parent, nodes) {
  const current = Array.from(parent.children);
  if (current.length === nodes.length && current.every((n, i) => n === nodes[i])) return;
  parent.replaceChildren(...nodes);
}

function captureListView(list) {
  const focused = list.contains(document.activeElement) ? document.activeElement : null;
  const bounds = list.getBoundingClientRect();
  const logs = [];
  for (const row of rows.values()) {
    if (!row.node.open || !row.log.open || !list.contains(row.pre)) continue;
    const rect = row.log.getBoundingClientRect();
    if (!rect.height) continue; // A row can be under a closed “recent” group.
    logs.push({ row, top: row.pre.scrollTop, left: row.pre.scrollLeft, rect });
  }
  const activeLog = logs.find(({ row }) => row.log.contains(focused))
    || logs.filter(({ rect }) => rect.bottom > bounds.top && rect.top < bounds.bottom)
      .sort((a, b) => a.rect.top - b.rect.top)[0];
  const anchor = activeLog ? activeLog.row.log.firstElementChild : focused;
  return { focused, logs, anchor, y: anchor?.getBoundingClientRect().top, top: list.scrollTop };
}

function restoreListView(list, view) {
  const { focused, logs, anchor, y, top } = view;
  if (focused && document.activeElement !== focused && list.contains(focused)) {
    focused.focus({ preventScroll: true });
  }
  for (const { row, top, left } of logs) {
    if (!list.contains(row.pre) || !row.pre.getBoundingClientRect().height) continue;
    if (row.pre.scrollTop !== top) row.pre.scrollTop = top;
    if (row.pre.scrollLeft !== left) row.pre.scrollLeft = left;
  }
  if (anchor && list.contains(anchor)) {
    const rect = anchor.getBoundingClientRect();
    if (rect.height) {
      const delta = rect.top - y;
      if (Math.abs(delta) > 0.5) list.scrollTop += delta;
      return;
    }
  }
  if (list.scrollTop !== top) list.scrollTop = top;
}

function finite(text) {
  const at = millis(text);
  return Number.isFinite(at) ? at : Infinity;
}

function render(next) {
  if (!next || next.observation < snapshot?.observation) return;
  snapshot = next;
  const list = el('list');
  const view = captureListView(list);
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
  place(list, shown);
  const at = new Date(millis(snapshot.observed_at));
  el('asOf').textContent = Number.isFinite(at.getTime()) ? `${pad(at.getHours())}:${pad(at.getMinutes())} 기준` : '';
  fitNames();
  restoreListView(list, view);
  renderProjects(snapshot.projects);
  settleAdd();
}

// Middle truncation that keeps the tail (the identifying end of a feature name, up to 8 characters).
// The shortest form of the name is reserved first; the project and branch share what is left.
function fitNames() {
  for (const row of rows.values()) {
    const n = row.feature;
    if (!n.isConnected) continue;
    const raw = Array.from(n.dataset.full || '');
    const tail = Math.min(8, Math.max(1, raw.length - 1));
    const short = (head) => raw.slice(0, head).join('') + '…' + raw.slice(-tail).join('');
    const beside = [];
    for (let s = n.nextElementSibling; s; s = s.nextElementSibling) if (!s.hidden) beside.push(s);
    const gap = (s) => (parseFloat(getComputedStyle(s).marginLeft) || 0) + 1;
    const range = document.createRange();
    const measure = () => { range.selectNodeContents(n); return range.getBoundingClientRect().width; };
    const width = n.parentNode.clientWidth - 4;
    n.textContent = raw.length > tail + 1 ? short(1) : raw.join('');
    const rest = width - measure() - beside.reduce((sum, s) => sum + gap(s), 0);
    const share = Math.max(0, Math.min(width * 0.42, rest / (beside.length || 1)));
    for (const s of beside) s.style.maxWidth = `${Math.floor(share)}px`;
    n.textContent = raw.join('');
    n.setAttribute('aria-label', raw.join(''));
    const max = width - beside.reduce((sum, s) => sum + s.offsetWidth + gap(s), 0);
    if (max <= 0) continue;
    for (let head = raw.length - tail - 1; head >= 1 && measure() > max; head--) n.textContent = short(head);
  }
}

const projectItems = new Map();
const projectArea = unconnected();
const folders = make('div', 'folders');
folders.hidden = true;
el('projects').append(projectArea, folders);

function projectAddButton() {
  const button = make('button', 'secondary', '프로젝트 추가');
  button.type = 'button';
  button.dataset.add = '';
  addButtons.push(button);
  return button;
}

// The visible add button takes the focus, or the header button on a screen without one.
function focusAdd() {
  const button = addButtons.find((b) => b.isConnected && !b.closest('[hidden]'));
  (button || el('projectButton')).focus();
}

function showToast(role, text) {
  const toast = el('projectToast');
  clearTimeout(toastTimer);
  toast.className = role === 'alert' ? 'toast error' : 'toast';
  toast.setAttribute('role', role);
  el('toastText').textContent = text;
  el('toastRetry').hidden = !unlisted;
  toast.hidden = false;
}

function hideToast() {
  const toast = el('projectToast');
  const focused = toast.contains(document.activeElement);
  clearTimeout(toastTimer);
  unlisted = null;
  toast.hidden = true;
  if (focused) focusAdd();
}

// Ends the wait for a registration once the list has read it. An entry of before the add has the same
// id, so the number decides too; one read as DISCONNECTED was disconnected after the add.
function settleAdd() {
  if (!unlisted || !snapshot || snapshot.registration < unlisted.registration) return;
  const added = unlisted;
  const project = snapshot.projects.find((p) => p.id === added.id);
  if (!project) return;
  hideToast();
  if (project.status === 'ACTIVE') announce(added);
}

// The outcome notice of a registration, shown once when the list has the project.
function announce(added) {
  showToast('status', ADD_NOTICES[added.outcome]);
  toastTimer = setTimeout(hideToast, NOTICE_MS);
}

// Adds and disconnects run one after another, so no answer belongs to an earlier change than the one
// the toast is about.
function inOrder(change) {
  const answer = changes.then(change);
  changes = answer.catch(() => {});
  return answer;
}

async function reload(added) {
  unlisted = added;
  try {
    await refresh();
  } catch {
    // The snapshot shown decides below.
  }
  settleAdd();
  if (unlisted === added) showToast('alert', REFRESH_FAILED);
}

async function add() {
  let added;
  try {
    added = await inOrder(() => invoke('add_project'));
  } catch (error) {
    const code = ADD_ERRORS.has(error) ? error : 'PROJECT_ADD_FAILED';
    showToast('alert', `[${code}] ${ADD_ERRORS.get(code)}`);
    return;
  }
  if (added) await reload(added);
}

// One add or list retry at a time; it replaces the toast of the one before.
async function attempt(action) {
  if (busy) return;
  busy = true;
  hideToast();
  for (const button of addButtons) {
    button.disabled = true;
    button.setAttribute('aria-busy', 'true');
  }
  try {
    await action();
  } finally {
    busy = false;
    for (const button of addButtons) {
      button.disabled = false;
      button.removeAttribute('aria-busy');
    }
    focusAdd();
  }
}

function projectItem(p) {
  const item = make('div', 'folder');
  const text = make('div');
  const name = make('span');
  const path = make('span', 'path');
  const note = make('span', 'note');
  const button = make('button', 'secondary', '연결 해제');
  button.type = 'button';
  button.addEventListener('click', () => {
    inOrder(() => invoke('disconnect_project', { id: p.id })).then(() => {
      if (unlisted?.id === p.id) hideToast();
      return refresh();
    }).catch(() => {});
  });
  text.append(name, path, note);
  item.append(text, button);
  return { item, name, path, note, button };
}

function renderProjects(projects) {
  const active = projects.filter((p) => p.status === 'ACTIVE');
  const ids = new Set(active.map((p) => p.id));
  for (const id of projectItems.keys()) if (!ids.has(id)) projectItems.delete(id);
  const items = active.map((p) => {
    if (!projectItems.has(p.id)) projectItems.set(p.id, projectItem(p));
    const view = projectItems.get(p.id);
    setText(view.name, basename(p.path));
    setText(view.path, p.path);
    setText(view.note, p.diagnostics.length ? (HINTS[p.diagnostics[0].code] || '프로젝트 상태를 확인할 수 없어요') : '');
    view.note.hidden = !p.diagnostics.length;
    view.button.setAttribute('aria-label', `${basename(p.path)} 연결 해제`);
    return view.item;
  });
  describeConnect(projectArea, active.length);
  place(folders, items);
  folders.hidden = !active.length;
}

function setProjects(on) {
  el('projects').hidden = !on;
  el('list').hidden = on;
  el('projectLabel').textContent = on ? '피처 목록' : '프로젝트';
  el('projectButton').setAttribute('aria-expanded', String(on));
  if (!on) fitNames();
}

function refresh() {
  return invoke('get_snapshot').then(render);
}

el('projectButton').addEventListener('click', () => setProjects(el('projects').hidden));
document.addEventListener('click', (event) => {
  if (event.target.closest('[data-add]')) attempt(add);
});
el('toastRetry').addEventListener('click', () => {
  const added = unlisted;
  attempt(() => reload(added));
});
el('toastClose').addEventListener('click', hideToast);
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
