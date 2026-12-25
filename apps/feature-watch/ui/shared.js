'use strict';
// Display code of the popover and the phone page. It runs without the Tauri bridge.
const SVG = 'http://www.w3.org/2000/svg';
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

// Milliseconds the clock of the Mac is ahead of this device; the popover runs on the Mac and keeps 0.
let clockOffset = 0;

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
const secondsSince = (text) => (Date.now() + clockOffset - millis(text)) / 1000;

function finite(text) {
  const at = millis(text);
  return Number.isFinite(at) ? at : Infinity;
}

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
  const today = new Date(Date.now() + clockOffset);
  const yesterday = new Date(today.getFullYear(), today.getMonth(), today.getDate() - 1);
  if (d.toDateString() === today.toDateString()) return hms;
  if (d.toDateString() === yesterday.toDateString()) return `어제 ${hms}`;
  return `${d.getMonth() + 1}월 ${d.getDate()}일 ${hms}`;
}

function featureName(f) {
  return f.feature_id || basename(f.worktree);
}

function setText(node, text) {
  if (node.textContent !== text) node.textContent = text;
}

function totalText(f) {
  if (f.finished) return clock(f.times.total_elapsed_sec);
  return clock(secondsSince(f.times.run_started_at));
}

function eventText(f, observedAt) {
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
    case 'UNREADABLE': return since(observedAt, (d) => `최근 확인 ${d} 전`);
    default: return since(t.last_activity_at, (d) => `${d} 전 활동`);
  }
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
  const shown = [parts.length ? parts.join(' / ') : '금액 미관측'];
  const total = cost.feature_total;
  if (total) {
    shown.push(`피처 확인 ${money(total.confirmed_cost_usd)} (자식 ${money(total.child_confirmed_cost_usd)}, 부모 ${money(total.parent_confirmed_cost_usd)}, Explore ${money(total.explore_confirmed_cost_usd)})`);
    note.push(total.complete ? '완전 집계' : `부분 집계: ${total.incomplete_reasons.join(', ')}`);
    const out = total.excluded;
    const sharedCost = out.parent_shared.estimated_cost_usd + out.explore_shared.estimated_cost_usd;
    const unattributedCost = out.parent_unattributed_in_window.estimated_cost_usd + out.explore_unattributed.estimated_cost_usd;
    note.push(`제외: 공유 ${money(sharedCost)}, 미귀속 ${money(unattributedCost)}`);
  } else note.push('Explore와 피처 합계 미집계');
  if (cost.stale) note.push('이후 호출 미포함');
  return { main: shown.join(' / '), note: note.join(' / ') };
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

// Avoid detaching rows when their order has not changed.
function place(parent, nodes) {
  const current = Array.from(parent.children);
  if (current.length === nodes.length && current.every((n, i) => n === nodes[i])) return;
  parent.replaceChildren(...nodes);
}
