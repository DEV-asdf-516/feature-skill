// The add action, its busy state and focus, the toast and the retry of the list query.
(() => {
  const { answers, calls, el, equal, settle } = page;
  const CODES = {
    PICKER_OPEN_FAILED: '폴더 선택 창을 열지 못했어요. 다시 시도해 주세요.',
    NOT_GIT_REPOSITORY: 'Git 저장소를 찾지 못했어요. 원본 저장소 폴더를 선택해 주세요.',
    PROJECT_SAVE_FAILED: '연결 정보를 저장하지 못했어요. 저장 위치의 쓰기 권한을 확인해 주세요.',
    PROJECT_ADD_FAILED: '프로젝트를 추가하지 못했어요. 잠시 후 다시 시도해 주세요.',
    PROJECT_PATH_MISSING: '선택한 폴더를 찾지 못했어요. 폴더 위치를 확인하고 다시 선택해 주세요.',
    PROJECT_UNREADABLE: '선택한 폴더를 읽지 못했어요. 폴더 권한을 확인해 주세요.',
  };
  const REFRESH_FAILED = '[PROJECT_REFRESH_FAILED] 프로젝트는 연결됐어요. 목록을 다시 불러와 주세요.';

  const toast = el('projectToast');
  const header = el('projectButton');
  const project = (id, status = 'ACTIVE') => ({ id, path: `/work/${id}`, status, diagnostics: [] });
  // Every snapshot built is a later observation than the ones before it.
  let observation = 0;
  const snapshotOf = (registration, ...projects) => ({
    observed_at: '2026-12-21T03:00:00Z', observation: ++observation, registration, projects, features: [],
  });
  const buttonOf = (text) => page.all((n) => n.tagName === 'BUTTON' && page.visible(n) && n.textContent === text);
  const addButton = () => {
    const shown = buttonOf('프로젝트 추가');
    equal(shown.length, 1, 'visible add buttons');
    return shown[0];
  };
  const toastText = () => (toast.hidden ? null : el('toastText').textContent);
  const listed = () => page.all((n) => n.className === 'folder' && page.visible(n)).length;

  // What the app would answer and send now.
  let current;
  const show = (snapshot) => {
    current = snapshot;
    page.emit('snapshot', snapshot);
  };
  const screen = async (projects) => {
    if (el('projects').hidden === projects) page.activate(header);
    await settle();
  };
  const start = async (snapshot, projects) => {
    answers.get_snapshot = () => current;
    show(snapshot);
    await screen(projects);
    calls.length = 0;
  };
  const add = async (answer) => {
    answers.add_project = answer;
    page.activate(addButton());
    await settle();
  };
  const reject = (value) => () => Promise.reject(value);
  const disconnect = async (answer) => {
    answers.disconnect_project = answer;
    page.activate(buttonOf('연결 해제')[0]);
    await settle();
  };

  page.run({
    async 'every entry screen runs one add per attempt and recovers after a cancel'() {
      const screens = [[snapshotOf(0), false], [snapshotOf(0), true], [snapshotOf(0, project('a')), true]];
      for (const [snapshot, projects] of screens) {
        await start(snapshot, projects);
        for (let attempt = 1; attempt <= 2; attempt++) {
          const picker = page.pending();
          answers.add_project = () => picker.promise;
          const button = addButton();
          page.activate(button);
          equal([button.disabled, button.getAttribute('aria-busy')], [true, 'true'], 'busy at once');
          page.activate(button);
          page.activate(button);
          // A snapshot or another screen during the pick gives no second way in.
          page.emit('snapshot', snapshot);
          await screen(!projects);
          for (const other of buttonOf('프로젝트 추가')) {
            equal(other.disabled, true, 'add button of the other screen');
            page.activate(other);
          }
          await screen(projects);
          equal(calls.filter((c) => c === 'add_project').length, attempt, 'add commands');

          picker.resolve(null);
          await settle();
          equal(toastText(), null, 'toast after a cancel');
          equal(el('projects').hidden, !projects, 'same screen');
          equal(addButton() === button, true, 'same button');
          equal([button.disabled, button.getAttribute('aria-busy')], [false, null], 'ready again');
          equal(document.activeElement === button, true, 'focus on the add button');
        }
        equal(calls.includes('get_snapshot'), false, 'no list query after a cancel');
      }
    },

    async 'each outcome has its own notice that goes away by itself'() {
      const notices = {
        ADDED: '프로젝트를 연결했어요.',
        REACTIVATED: '프로젝트를 다시 연결했어요.',
        REFRESHED: '이미 연결된 프로젝트예요. 연결 정보를 새로 고쳤어요.',
      };
      for (const [outcome, text] of Object.entries(notices)) {
        for (const projects of [false, true]) {
          await start(snapshotOf(0), projects);
          await add(() => {
            current = snapshotOf(1, project('a'));
            return { outcome, id: 'a', registration: 1 };
          });
          equal([toastText(), toast.getAttribute('role')], [text, 'status'], outcome);
          equal(el('toastRetry').hidden, true, 'no retry in a notice');
          equal(calls, ['add_project', 'get_snapshot'], 'commands');
          equal(listed(), projects ? 1 : 0, 'rows');
          equal(document.activeElement === (projects ? addButton() : header), true, 'focus');
          page.advance(10000);
          equal(toastText(), null, 'notice after a few seconds');
        }
      }
    },

    async 'an error shows its code and text and stays until it is answered'() {
      for (const [code, text] of Object.entries(CODES)) {
        await start(snapshotOf(0), false);
        await add(reject(code));
        const shown = `[${code}] ${text}`;
        equal([toastText(), toast.getAttribute('role')], [shown, 'alert'], code);
        equal(el('toastRetry').hidden, true, 'no list retry');
        equal(document.activeElement === addButton(), true, 'focus on the add button');
        const writes = el('toastText').textWrites;
        show(snapshotOf(0));
        show(snapshotOf(5, project('b')));
        await screen(true);
        page.advance(3600000);
        await screen(false);
        show(snapshotOf(0));
        equal([toastText(), el('toastText').textWrites], [shown, writes], 'announced once and kept');

        const picker = page.pending();
        await add(() => picker.promise);
        equal(toastText(), null, 'cleared by the new attempt');
        picker.reject(code);
        await settle();
        equal(toastText(), shown, 'the same error again');
        page.activate(buttonOf('닫기')[0]);
        equal(toastText(), null, 'closed');
        equal(document.activeElement === addButton(), true, 'focus after closing');
      }
    },

    async 'an unknown rejection is a failed add without the received value'() {
      const values = [
        'SOMETHING_ELSE', 'cannot open /Users/someone/secret', 'toString', '', null, undefined, 7,
        { message: '/Users/someone/secret' }, new Error('/Users/someone/secret'), ['NOT_GIT_REPOSITORY'],
        'PROJECT_REFRESH_FAILED',
      ];
      for (const value of values) {
        await start(snapshotOf(0), true);
        await add(reject(value));
        equal(toastText(), `[PROJECT_ADD_FAILED] ${CODES.PROJECT_ADD_FAILED}`, String(value));
      }
    },

    async 'an older snapshot keeps the refresh error until a current one arrives'() {
      await start(snapshotOf(0), true);
      await add(() => ({ outcome: 'ADDED', id: 'a', registration: 1 }));
      equal([toastText(), toast.getAttribute('role')], [REFRESH_FAILED, 'alert'], 'outdated query');
      equal(el('toastRetry').textContent, '다시 불러오기', 'retry button');
      show(snapshotOf(0));
      show(snapshotOf(0, project('a', 'DISCONNECTED')));
      equal(toastText(), REFRESH_FAILED, 'the entry before the add');
      show(snapshotOf(1, project('a')));
      equal([toastText(), toast.getAttribute('role'), listed()], ['프로젝트를 연결했어요.', 'status', 1], 'current snapshot');
      page.advance(10000);
      equal(toastText(), null, 'notice after a few seconds');
      equal(calls.filter((c) => c === 'add_project').length, 1, 'add commands');
    },

    async 'the retry of a failed query repeats the query only'() {
      await start(snapshotOf(0), true);
      answers.get_snapshot = reject('/Users/someone/secret');
      await add(() => ({ outcome: 'ADDED', id: 'a', registration: 1 }));
      equal(toastText(), REFRESH_FAILED, 'failed query');
      calls.length = 0;
      page.activate(el('toastRetry'));
      await settle();
      equal([toastText(), calls], [REFRESH_FAILED, ['get_snapshot']], 'failed retry');

      calls.length = 0;
      answers.get_snapshot = () => snapshotOf(1, project('a'));
      page.activate(el('toastRetry'));
      await settle();
      equal([toastText(), calls, listed()], ['프로젝트를 연결했어요.', ['get_snapshot'], 1], 'retry');
      equal(document.activeElement === addButton(), true, 'focus after the retry');
    },

    async 'a periodic snapshot resolves a failed query without the retry'() {
      await start(snapshotOf(0), false);
      answers.get_snapshot = reject('no');
      await add(() => ({ outcome: 'ADDED', id: 'a', registration: 1 }));
      equal(toastText(), REFRESH_FAILED, 'failed query');
      el('toastRetry').focus();
      show(snapshotOf(2, project('a')));
      equal(toastText(), '프로젝트를 연결했어요.', 'periodic snapshot');
      equal(document.activeElement === header, true, 'focus leaves the removed button');
      equal(calls, ['add_project', 'get_snapshot'], 'commands');
    },

    async 'a project that was ACTIVE before counts only with the number of the add'() {
      await start(snapshotOf(3, project('a')), true);
      await add(() => ({ outcome: 'REFRESHED', id: 'a', registration: 4 }));
      equal(toastText(), REFRESH_FAILED, 'earlier number');
      show(snapshotOf(3, project('a')));
      equal(toastText(), REFRESH_FAILED, 'earlier number again');
      show(snapshotOf(4, project('a')));
      equal([toastText(), listed()], ['이미 연결된 프로젝트예요. 연결 정보를 새로 고쳤어요.', 1], 'number of the add');
      equal(calls.filter((c) => c === 'add_project').length, 1, 'add commands');
    },

    async 'an answer that arrives late never replaces a newer observation'() {
      const [query, first, latest] = [snapshotOf(0), snapshotOf(0), snapshotOf(1, project('a'))];
      await start(first, true);
      const answer = page.pending();
      answers.get_snapshot = () => answer.promise;
      await add(() => ({ outcome: 'ADDED', id: 'a', registration: 1 }));
      show(latest);
      answer.resolve(query);
      await settle();
      equal([toastText(), listed()], ['프로젝트를 연결했어요.', 1], 'late query');
      page.emit('snapshot', first);
      equal([toastText(), listed()], ['프로젝트를 연결했어요.', 1], 'late event');
      await screen(false);
      await screen(true);
      equal(listed(), 1, 'opened again');

      answers.get_snapshot = () => current;
      await disconnect(() => { current = snapshotOf(1, project('a', 'DISCONNECTED')); });
      page.emit('snapshot', latest);
      equal(listed(), 0, 'late event after a disconnect');
      show(snapshotOf(0, project('b')));
      equal(listed(), 1, 'a new storage location with a lower number');
    },

    async 'a disconnect ends the wait for the registration of its project only'() {
      const off = () => snapshotOf(4, project('a', 'DISCONNECTED'), project('b'));
      const waiting = async () => {
        await start(snapshotOf(3, project('a'), project('b')), true);
        answers.get_snapshot = reject('no');
        await add(() => ({ outcome: 'REFRESHED', id: 'a', registration: 4 }));
        equal(toastText(), REFRESH_FAILED, 'failed query');
      };

      await waiting();
      await disconnect(() => { answers.get_snapshot = off; });
      equal([toastText(), listed()], [null, 1], 'disconnected');
      show(off());
      equal(toastText(), null, 'later snapshot');

      await waiting();
      await disconnect(() => {});
      equal(toastText(), null, 'disconnected while the query still fails');

      for (const end of [(late) => late.reject('no'), (late) => late.resolve(snapshotOf(3, project('a'), project('b')))]) {
        await waiting();
        const late = page.pending();
        answers.get_snapshot = () => late.promise;
        page.activate(el('toastRetry'));
        await disconnect(() => { answers.get_snapshot = reject('no'); });
        end(late);
        await settle();
        equal(toastText(), null, 'retry that ends after the disconnect');
      }

      await waiting();
      answers.disconnect_project = () => {};
      page.activate(buttonOf('연결 해제')[1]);
      await settle();
      equal(toastText(), REFRESH_FAILED, 'another project');
      answers.disconnect_project = reject('no');
      page.activate(buttonOf('연결 해제')[0]);
      await settle();
      equal(toastText(), REFRESH_FAILED, 'failed disconnect');
    },

    async 'an add and a disconnect wait for the answer of the one before'() {
      const both = () => snapshotOf(3, project('a'), project('b'));
      const changes = () => calls.filter((c) => c !== 'get_snapshot');

      // The disconnect is answered only after its result was listed and the project was added again.
      await start(both(), true);
      const off = page.pending();
      await disconnect(() => off.promise);
      show(snapshotOf(3, project('a', 'DISCONNECTED'), project('b')));
      answers.get_snapshot = reject('no');
      await add(() => ({ outcome: 'REACTIVATED', id: 'a', registration: 4 }));
      equal([changes(), addButton().disabled], [['disconnect_project'], true], 'add waits and is busy');
      off.resolve();
      await settle();
      equal(changes(), ['disconnect_project', 'add_project'], 'add after the disconnect');
      equal([toastText(), el('toastRetry').hidden], [REFRESH_FAILED, false], 'error and retry of the new add');
      show(snapshotOf(4, project('a'), project('b')));
      equal([toastText(), listed()], ['프로젝트를 다시 연결했어요.', 2], 'notice of the new add');

      // The add is answered only after the disconnect was requested; each answer ends the wait.
      const answersOfAdd = [
        [(added) => added.resolve({ outcome: 'REFRESHED', id: 'a', registration: 4 }), null],
        [(added) => added.resolve(null), null],
        [(added) => added.reject('NOT_GIT_REPOSITORY'), `[NOT_GIT_REPOSITORY] ${CODES.NOT_GIT_REPOSITORY}`],
      ];
      for (const [answer, toastAfter] of answersOfAdd) {
        await start(both(), true);
        answers.get_snapshot = reject('no');
        const added = page.pending();
        await add(() => added.promise);
        await disconnect(() => {});
        equal(changes(), ['add_project'], 'disconnect waits');
        answer(added);
        await settle();
        equal(changes(), ['add_project', 'disconnect_project'], 'disconnect after the add');
        equal([toastText(), addButton().disabled], [toastAfter, false], 'after both');
        show(snapshotOf(4, project('a', 'DISCONNECTED'), project('b')));
        equal([toastText(), listed()], [toastAfter, 1], 'later snapshot');
      }

      // A failed disconnect lets the next one run.
      await start(both(), true);
      await disconnect(reject('no'));
      await disconnect(() => { current = snapshotOf(3, project('a', 'DISCONNECTED'), project('b')); });
      equal([changes(), listed()], [['disconnect_project', 'disconnect_project'], 1], 'disconnect again');
    },

    async 'a new attempt drops the wait for the earlier add'() {
      await start(snapshotOf(0), true);
      await add(() => ({ outcome: 'ADDED', id: 'a', registration: 1 }));
      await add(reject('NOT_GIT_REPOSITORY'));
      show(snapshotOf(1, project('a')));
      equal(toastText(), `[NOT_GIT_REPOSITORY] ${CODES.NOT_GIT_REPOSITORY}`, 'the later error stays');
    },
  });
})();
