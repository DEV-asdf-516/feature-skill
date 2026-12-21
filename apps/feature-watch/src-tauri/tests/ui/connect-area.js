// The connect area on its three screens, the project rows below it and the connected feature list.
(() => {
  const { answers, calls, el, equal, settle } = page;
  const ZERO = ['프로젝트를 연결하세요', '원본 저장소를 선택하면 실행 중인 피처를 찾습니다.'];
  const MORE = '다른 원본 저장소를 선택해 프로젝트를 추가할 수 있습니다.';

  const project = (id, status = 'ACTIVE', diagnostics = []) => ({ id, path: `/work/${id}`, status, diagnostics });
  const gone = project('gone', 'DISCONNECTED');
  const many = (count) => Array.from({ length: count }, (_, i) => project(`p${i}`));
  const snapshotOf = (projects, features = []) => ({
    observed_at: '2026-12-21T03:00:00Z', registration: 0, projects, features,
  });
  const running = {
    key: 'k', project_id: 'a', feature_id: 'feature_1', worktree: '/work/a-feature_1', branch: 'feature/feature_1',
    category: 'RUNNING', label: '구현 중', attention: false, stage: 'worker', status: 'RUNNING', reason: null,
    native: null, runtime: null, finished: null, progress: { done: 1, total: 3 },
    times: { run_started_at: '2026-12-21T02:00:00Z', state_since: null, last_activity_at: null },
  };

  const shown = (test) => page.all((n) => page.visible(n) && test(n));
  const ofClass = (name) => shown((n) => n.className.split(' ').includes(name));
  const addButtons = () => shown((n) => n.tagName === 'BUTTON' && n.textContent === '프로젝트 추가');
  const shape = (node) => [node.tagName, node.className, node.getAttribute('href'), node.children.map(shape)];

  let current;
  const show = (snapshot) => {
    current = snapshot;
    page.emit('snapshot', snapshot);
  };
  answers.get_snapshot = () => current;
  const open = async (projects) => {
    if (el('projects').hidden === projects) page.activate(el('projectButton'));
    await settle();
  };
  // The only connect area on the screen, first below the header, with the given texts.
  const area = (title, body) => {
    equal(ofClass('blank').length, 1, 'connect areas');
    const node = ofClass('blank')[0];
    equal(node.parentNode.children.indexOf(node), 0, 'first on its screen');
    equal(node.children.map((n) => n.tagName), ['SVG', 'H2', 'P', 'BUTTON'], 'order');
    equal(node.children[0].firstElementChild.getAttribute('href'), '#i-folder-plus', 'icon');
    equal(node.children.slice(1, 3).map((n) => n.textContent), [title, body], 'texts');
    equal([addButtons().length, addButtons()[0] === node.children[3]], [1, true], 'one add button');
    return node;
  };

  page.run({
    async 'zero ACTIVE projects show the area only on both screens'() {
      for (const projects of [[], [gone]]) {
        show(snapshotOf(projects));
        await open(false);
        const list = area(...ZERO);
        await open(true);
        const screen = area(...ZERO);
        equal(shape(screen), shape(list), 'same component');
        equal([ofClass('folders').length, ofClass('folder').length], [0, 0], 'divider and rows');
      }
    },

    async 'the project screen counts and lists ACTIVE projects below the same area'() {
      show(snapshotOf([]));
      await open(true);
      const first = area(...ZERO);
      for (const count of [1, 2, 40, 1]) {
        show(snapshotOf([gone, ...many(count)]));
        const node = area(`연결된 프로젝트 ${count}개`, MORE);
        equal([node === first, shape(node)], [true, shape(first)], 'the area stays');
        const [rows] = ofClass('folders');
        equal(rows.parentNode === node.parentNode && !rows.contains(node), true, 'area outside the rows');
        equal(rows.children.length, count, 'rows');
        equal(rows.children.every((n) => n.className === 'folder'), true, 'only rows in the list');
      }
    },

    async 'a row has name, path and diagnostic on the left and its button on the right'() {
      const long = { ...project('long', 'ACTIVE', [{ code: 'PROJECT_UNREADABLE', message: 'raw' }]) };
      long.path = `/work/${'deep/'.repeat(60)}long`;
      const other = project('other', 'ACTIVE', [{ code: 'NEW_CODE', message: 'raw' }]);
      show(snapshotOf([long, project('plain'), other]));
      await open(true);
      const rows = ofClass('folder').map((row) => {
        equal(row.children.map((n) => n.tagName), ['DIV', 'BUTTON'], 'columns');
        const [left, button] = row.children;
        equal([button.textContent, left.children[1].className], ['연결 해제', 'path'], 'button and path');
        return left.children.filter(page.visible).map((n) => n.textContent);
      });
      equal(rows, [
        ['long', long.path, '경로를 읽을 수 없어요. 폴더 권한을 확인하세요'],
        ['plain', '/work/plain'],
        ['other', '/work/other', '프로젝트 상태를 확인할 수 없어요'],
      ], 'rows');

      const before = ofClass('folder');
      before[1].children[1].focus();
      show(snapshotOf([long, project('plain'), other]));
      equal(ofClass('folder').every((n, i) => n === before[i]), true, 'rows keep their elements');
      equal(document.activeElement === before[1].children[1], true, 'focus stays');
    },

    async 'disconnecting removes the row at once and ends in the zero area'() {
      show(snapshotOf([project('a'), project('b')]));
      await open(true);
      answers.disconnect_project = ({ id }) => {
        const projects = current.projects.map((p) => (p.id === id ? { ...p, status: 'DISCONNECTED' } : p));
        current = snapshotOf(projects);
      };
      calls.length = 0;
      page.activate(ofClass('folder')[0].children[1]);
      await settle();
      area('연결된 프로젝트 1개', MORE);
      equal(ofClass('folder').map((n) => n.children[0].children[0].textContent), ['b'], 'row left');
      page.activate(ofClass('folder')[0].children[1]);
      await settle();
      area(...ZERO);
      equal([ofClass('folders').length, ofClass('folder').length], [0, 0], 'divider and rows');
      equal(calls, ['disconnect_project', 'get_snapshot', 'disconnect_project', 'get_snapshot'], 'commands');
      await open(false);
      area(...ZERO);
    },

    async 'the connected feature list has no connect area and keeps its content'() {
      for (const count of [1, 3]) {
        show(snapshotOf([project('a'), gone, ...many(count - 1)]));
        await open(false);
        equal(addButtons().length, 0, 'add buttons');
        equal(el('list').children.length, 1, 'only the empty state');
        const empty = el('list').children[0];
        equal(empty.children.map((n) => n.tagName), ['SVG', 'H2', 'P'], 'empty state');
        equal(empty.children[0].firstElementChild.getAttribute('href'), '#i-monitor-check', 'icon');
        equal(empty.children.slice(1).map((n) => n.textContent),
          ['진행 중인 피처가 없습니다', '등록한 프로젝트에서 피처를 시작하면 여기에 표시됩니다.'], 'texts');

        show(snapshotOf(current.projects, [running]));
        equal([addButtons().length, ofClass('blank').length], [0, 0], 'no area next to a feature');
        equal(el('list').children.map((n) => n.className.trim()), ['run'], 'feature row');
        const texts = (name) => ofClass(name).map((n) => n.textContent);
        equal([texts('feature'), texts('reason')], [['feature_1'], ['구현 중']], 'name and state');
        equal(texts('project').slice(0, 1), ['a'], 'project');
        equal(texts('unit-count'), ['구현 유닛 1/3 완료'], 'stage');
      }
    },
  });
})();
