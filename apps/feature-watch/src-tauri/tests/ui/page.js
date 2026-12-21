// Runs the unchanged ui/app.js without a window: the elements of ui/index.html, or of the page a script
// before this one names in PAGE with more document properties, a scripted bridge
// and a clock that moves only when a scenario advances it. The working directory is ui/.
const page = (() => {
  const VOID = new Set(['meta', 'link', 'use', 'path', 'circle', 'rect', 'line']);
  const calls = [];
  const answers = {};
  const events = {};
  let focused = null;

  class Node {
    constructor(tag) {
      this.tagName = tag.toUpperCase();
      this.attributes = new Map();
      this.childNodes = [];
      this.parentNode = null;
      this.listeners = {};
      this.style = {};
      this.scrollTop = 0;
      this.clientWidth = 1000;
      this.offsetWidth = 0;
      this.textWrites = 0;
      this.dataset = new Proxy({}, {
        get: (_, key) => this.getAttribute(`data-${key}`) ?? undefined,
        set: (_, key, value) => { this.setAttribute(`data-${key}`, value); return true; },
      });
    }
    getAttribute(name) { return this.attributes.has(name) ? this.attributes.get(name) : null; }
    setAttribute(name, value) { this.attributes.set(name, String(value)); }
    removeAttribute(name) { this.attributes.delete(name); }
    toggle(name, on) { if (on) this.setAttribute(name, ''); else this.removeAttribute(name); }
    get hidden() { return this.attributes.has('hidden'); }
    set hidden(on) { this.toggle('hidden', on); }
    get disabled() { return this.attributes.has('disabled'); }
    set disabled(on) { this.toggle('disabled', on); }
    get className() { return this.getAttribute('class') || ''; }
    set className(value) { this.setAttribute('class', value); }
    get children() { return this.childNodes.filter((n) => n instanceof Node); }
    get firstElementChild() { return this.children[0] || null; }
    get nextElementSibling() {
      const siblings = this.parentNode ? this.parentNode.children : [];
      return siblings[siblings.indexOf(this) + 1] || null;
    }
    get lastChild() { return this.childNodes[this.childNodes.length - 1] || null; }
    get isConnected() { return document.documentElement.contains(this); }
    get textContent() {
      return this.childNodes.map((n) => (n instanceof Node ? n.textContent : n)).join('');
    }
    set textContent(text) {
      this.replaceChildren(...(text === '' ? [] : [String(text)]));
      this.textWrites++;
    }
    append(...nodes) {
      for (const node of nodes) {
        if (node instanceof Node) {
          node.remove();
          node.parentNode = this;
        }
        this.childNodes.push(node);
      }
    }
    remove() {
      if (!this.parentNode) return;
      this.parentNode.childNodes = this.parentNode.childNodes.filter((n) => n !== this);
      this.parentNode = null;
    }
    replaceChildren(...nodes) {
      for (const node of this.children) node.remove();
      this.childNodes = [];
      this.append(...nodes);
    }
    contains(node) {
      for (let n = node; n; n = n.parentNode) if (n === this) return true;
      return false;
    }
    querySelector(tag) { return descendants(this).find((n) => n.tagName === tag.toUpperCase()) || null; }
    closest(selector) {
      const name = selector.slice(1, -1);
      for (let n = this; n; n = n.parentNode) if (n.attributes.has(name)) return n;
      return null;
    }
    getBoundingClientRect() { return { top: 0, bottom: 0, width: 0, height: 0 }; }
    addEventListener(type, listener) { (this.listeners[type] ||= []).push(listener); }
    focus() { if (focusable(this)) focused = this; }
  }

  const focusable = (node) => node.isConnected && !node.disabled && !node.closest('[hidden]');
  const descendants = (node) => node.children.flatMap((n) => [n, ...descendants(n)]);

  function parse(html) {
    const root = new Node('html');
    let open = root;
    for (const [, close, tag, attributes, self, text] of html.matchAll(/<(\/?)([a-z][\w-]*)([^>]*?)(\/?)>|([^<]+)/gi)) {
      if (text !== undefined) {
        if (text.trim()) open.append(text);
      } else if (close) {
        open = open.parentNode || root;
      } else {
        const node = new Node(tag);
        for (const [, name, value] of attributes.matchAll(/([\w-]+)(?:="([^"]*)")?/g)) node.setAttribute(name, value ?? '');
        open.append(node);
        if (!self && !VOID.has(tag)) open = node;
      }
    }
    return root;
  }

  const document = {
    documentElement: parse(readFile(globalThis.PAGE?.file ?? 'index.html').replace(/<!doctype[^>]*>/i, '').replace(/^\s*<html[^>]*>|<\/html>\s*$/g, '')),
    listeners: {},
    // An element that is hidden, disabled or detached loses the focus.
    get activeElement() { return focused && focusable(focused) ? focused : null; },
    getElementById: (id) => descendants(document.documentElement).find((n) => n.getAttribute('id') === id) || null,
    createElement: (tag) => new Node(tag),
    createElementNS: (_, tag) => new Node(tag),
    addEventListener: Node.prototype.addEventListener,
    createRange: () => ({ selectNodeContents() {}, getBoundingClientRect: () => ({ width: 0 }) }),
  };

  function dispatch(target, event) {
    for (let n = target; n; n = n.parentNode) for (const listener of n.listeners[event.type] || []) listener(event);
    for (const listener of document.listeners[event.type] || []) listener(event);
  }

  let now = 0;
  let lastTimer = 0;
  const timers = new Map();
  const startTimer = (run, ms, every) => {
    timers.set(++lastTimer, { run, at: now + ms, every });
    return lastTimer;
  };

  globalThis.document = Object.assign(document, globalThis.PAGE?.document);
  globalThis.window = globalThis;
  globalThis.addEventListener = () => {};
  globalThis.getComputedStyle = () => ({ marginLeft: '0px' });
  globalThis.setTimeout = (run, ms) => startTimer(run, ms, 0);
  globalThis.setInterval = (run, ms) => startTimer(run, ms, ms);
  globalThis.clearTimeout = (id) => { timers.delete(id); };
  globalThis.clearInterval = globalThis.clearTimeout;
  globalThis.__TAURI__ = {
    core: {
      invoke(command, args) {
        calls.push(command);
        return new Promise((resolve) => { resolve(answers[command](args)); });
      },
    },
    event: { listen(name, listener) { events[name] = listener; } },
  };

  return {
    calls,
    answers,
    el: document.getElementById,
    visible: (node) => node.isConnected && !node.closest('[hidden]'),
    all: (test) => descendants(document.documentElement).filter(test),
    // A click, or Enter or Space on a focused button, which the browser turns into a click.
    activate(node) {
      if (!page.visible(node) || node.disabled) return;
      node.focus();
      dispatch(node, { type: 'click', target: node });
    },
    emit(name, payload) { events[name]({ payload }); },
    // Lets every promise that can settle do so.
    async settle() { for (let i = 0; i < 50; i++) await null; },
    advance(ms) {
      const end = now + ms;
      for (;;) {
        const due = [...timers].filter(([, t]) => t.at <= end).sort((a, b) => a[1].at - b[1].at)[0];
        if (!due) break;
        const [id, timer] = due;
        now = timer.at;
        if (timer.every) timer.at += timer.every;
        else timers.delete(id);
        timer.run();
      }
      now = end;
    },
    now: () => now,
    timers: () => timers.size,
    // A promise the scenario settles itself.
    pending() {
      const deferred = {};
      deferred.promise = new Promise((resolve, reject) => Object.assign(deferred, { resolve, reject }));
      return deferred;
    },
    equal(actual, expected, what) {
      const [a, b] = [JSON.stringify(actual), JSON.stringify(expected)];
      if (a !== b) throw new Error(`${what}: ${a} is not ${b}`);
    },
    // Runs the scenarios in order; the last line is printed only when all of them passed.
    async run(scenarios) {
      try {
        for (const [name, scenario] of Object.entries(scenarios)) {
          print(name);
          await scenario();
        }
        print('SCENARIOS PASSED');
      } catch (error) {
        print(`FAILED ${error}\n${error.stack}`);
        quit(1);
      }
    },
  };
})();

// app.js queries the snapshot while it loads.
page.answers.get_snapshot = () => null;
