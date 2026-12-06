import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

const fixture = JSON.parse(readFileSync(process.env.DSH_CANVAS_DELTA, 'utf8'));

class Element {
  children = [];
  moves = 0;
  dataset = {};
  attrs = new Map();
  classes = new Set();
  classList = {
    contains: s => this.className === s || this.classes.has(s),
    toggle: (s, on) => on ? this.classes.add(s) : this.classes.delete(s),
  };
  addEventListener() {}
  setAttribute(key, value) { this.attrs.set(key, value); }
  getAttribute(key) { return this.attrs.get(key); }
  get firstElementChild() { return this.children[0]; }
  get firstChild() { return this.firstElementChild; }
  get lastElementChild() { return this.children.at(-1); }
  get nextElementSibling() { return this.parent.children[this.parent.children.indexOf(this) + 1]; }
  appendChild(el) { this.insertBefore(el, null); }
  insertBefore(el, before) {
    if (el.parent) el.moves++;
    el.remove();
    el.parent = this;
    this.children.splice(before ? this.children.indexOf(before) : this.children.length, 0, el);
  }
  remove() {
    if (this.parent) this.parent.children.splice(this.parent.children.indexOf(this), 1);
    this.parent = null;
  }
  querySelectorAll(selector) {
    return this.children.flatMap((el) => [
      ...(selector === '.' + el.className ? [el] : []), ...el.querySelectorAll(selector),
    ]);
  }
  querySelector(selector) { return this.querySelectorAll(selector)[0]; }
}

function canvas({ rowHeight = 50, unpainted } = {}) {
  const chat = new Element();
  const observed = new Set(), samples = new Map();
  const posted = [], events = new EventTarget(), timers = new Map();
  let layouts = 0, nextTimer = 0;
  const heights = new Map(), observers = new Set();
  const height = el => {
    if (el.dataset.node !== unpainted?.node) return heights.get(el) ?? rowHeight;
    return el.classList.contains('dsh-off') && el.style.contentVisibility !== 'visible' ? 160 : unpainted.height;
  };
  const start = i => chat.children.slice(0, i).reduce((y, row) => y + height(row), 0);
  const body = { get scrollHeight() { return start(chat.children.length); } };
  const document = {
    body, getElementById: () => chat, createElement() {
      const el = new Element();
      el.style = {};
      el.getBoundingClientRect = () => {
        layouts++;
        const top = start(chat.children.indexOf(el)) - w.scrollY, size = height(el);
        return { top, bottom: top + size, height: size };
      };
      return el;
    },
  };
  const w = {
    document, innerHeight: 200, scrollY: 0,
    ResizeObserver: class {
      constructor(callback) { this.callback = callback; }
      observe(row) { this.row = row; observers.add(this); }
      disconnect() { observers.delete(this); }
    },
    addEventListener: events.addEventListener.bind(events),
    removeEventListener: events.removeEventListener.bind(events),
    setTimeout(fn) { timers.set(++nextTimer, fn); return nextTimer; },
    clearTimeout(id) { timers.delete(id); },
    scrollTo({ top }) { w.scrollY = Math.max(0, Math.min(top, body.scrollHeight - w.innerHeight)); },
    customElements: { get: () => true },
    IntersectionObserver: class {
      constructor(fn) { this.fn = fn; }
      observe(row) { samples.set(row, this.fn); observed.add(row); }
      unobserve(row) { observed.delete(row); }
    },
    DshTavern: { postMessage(raw) { posted.push(JSON.parse(raw)); } },
  };
  if (unpainted) {
    let y = 0;
    Object.defineProperty(w, 'scrollY', {
      get() { y = Math.max(0, Math.min(y, body.scrollHeight - w.innerHeight)); return y; },
      set(value) { y = value; },
    });
  }
  w.window = w;
  const script = fixture.page.match(/<script nonce="test">([\s\S]*)<\/script><\/body>/)[1];
  vm.runInNewContext(script, w);
  return {
    chat, observed, render: w.dsh.render, posted, events, w,
    get layouts() { return layouts; },
    intersect(row, seen) { samples.get(row)([{ target: row, isIntersecting: seen }]); },
    get waiting() { return observers.size; },
    queuedHeight() { return [...observers][0].callback; },
    resize(row, height) { heights.set(row, height); for (const o of [...observers]) if (o.row === row) o.callback(); },
    flush() { const work = [...timers.values()]; timers.clear(); work.forEach(f => f()); },
  };
}

test('full draw, append, reorder, edit, remove, empty and new path', () => {
  const { chat, render } = canvas();
  let retained;
  fixture.updates.forEach((update, i) => {
    render(update);
    const expected = fixture.expected[i];
    assert.deepEqual(chat.children.map((m) => [m.dataset.node, m.getAttribute('mesid'),
      m.getAttribute('ch_name'), m.querySelector('.mes_text').innerHTML]),
      expected.map((e) => [e.node, String(e.mesid), e.name, e.html]));
    if (i === 0) retained = chat.children[2];
    if (i >= 1 && i <= 3) assert.equal(chat.children.find((m) => m.dataset.node === 'node-13'), retained);
  });
});

test('removing or replacing an earlier row never detaches its surviving neighbours', () => {
  const { chat, observed, render } = canvas();
  const initial = fixture.expected[0];
  render(initial);
  const [, second, third] = chat.children;
  render({ length: 2, changes: [[0, 1, 0], [1, 2, 1]] });
  assert.deepEqual(chat.children.map((m) => m.moves), [0, 0]);
  assert.equal(chat.children[0], second);
  assert.equal(chat.children[1], third);

  render({ length: 2, changes: [[0, { ...initial[1], mesid: 0, html: '<p>Edited</p>' }]] });
  assert.notEqual(chat.children[0], second);
  assert.equal(chat.children[1], third);
  assert.equal(third.moves, 0);
  assert.deepEqual(observed, new Set(chat.children));
});

test('a replacement renderer restores the measured floor and offset after a scroll burst', () => {
  const list = Array.from({ length: 500 }, (_, i) => ({ ...fixture.expected[0][0], node: 'r' + i, mesid: i }));
  const old = canvas();
  old.render(list);
  assert.equal(old.w.scrollY, 24800); // An ordinary first draw still opens at the bottom.
  const before = old.layouts;
  for (let i = 0; i < 100; i++) {
    old.w.scrollY = 834 + i;
    old.events.dispatchEvent(new Event('scroll'));
  }
  old.flush();
  const reports = old.posted.filter(e => e.type === 'reading');
  assert.equal(reports.length, 1, 'coalesce 100 scroll positions into one bridge message');
  assert.equal(reports[0].node, 'r18');
  assert.equal(reports[0].top, -33);
  assert.ok(old.layouts - before <= 12, 'only probe the top visible floor');
  const fresh = canvas();
  fresh.render([{ ...list[0], node: 'new' }, ...list], reports[0]);
  assert.equal(fresh.posted.filter(e => e.type === 'reading').at(-1).top, -33);
  assert.equal(fresh.w.scrollY, 983, 'retain the floor when the prefix changes height');
  const missing = canvas();
  missing.render(list.slice(100), reports[0]);
  assert.equal(missing.w.scrollY, 19800);
  assert.equal(missing.posted.filter(e => e.type === 'reading').at(-1).node, null);

  old.w.scrollTo({ top: 99999 }); old.events.dispatchEvent(new Event('scroll')); old.flush();
  assert.equal(old.posted.filter(e => e.type === 'reading').at(-1).node, null);
  old.events.dispatchEvent(new Event('scroll')); old.flush();
  assert.equal(old.posted.filter(e => e.type === 'reading').length, 2);
  old.w.scrollY = 499; old.events.dispatchEvent(new Event('scroll'));
  old.events.dispatchEvent(new Event('pagehide')); old.flush();
  assert.equal(old.posted.filter(e => e.type === 'reading').length, 2);
});

test('a late height restores a deep card once unless the reader moves on', () => {
  const rows = Array.from({ length: 100 }, (_, i) => ({ ...fixture.expected[0][0], node: 'r' + i, mesid: i }));
  for (const cancel of [null, 'wheel', 'scroll', 'pagehide']) {
    const c = canvas();
    c.render(rows, { node: 'r30', top: -420 });
    assert.equal(c.w.scrollY, 1500);
    assert.equal(c.waiting, 1);
    const target = c.chat.children[30];
    c.resize(target, 150);
    assert.equal(c.w.scrollY, 1500);
    const queued = c.queuedHeight();
    if (cancel) {
      c.w.scrollY = 77;
      c.events.dispatchEvent(new Event(cancel));
    }
    c.resize(target, 930);
    queued(); // An already queued observer callback can outlive its listener.
    assert.equal(c.w.scrollY, cancel ? 77 : 1920);
    assert.equal(c.waiting, 0);
    c.w.scrollY = 100;
    c.resize(target, 1500);
    assert.equal(c.w.scrollY, 100);
  }
});

test('the restored row retains real layout until normal offscreen recycling resumes', () => {
  const c = canvas({ rowHeight: 1000, unpainted: { node: 'r1', height: 10000 } });
  c.w.innerHeight = 600;
  const rows = Array.from({ length: 4 }, (_, i) => ({ ...fixture.expected[0][0], node: 'r' + i, mesid: i }));
  c.render(rows, { node: 'r1', top: -7400 });
  const target = c.chat.children[1];
  assert.equal(c.w.scrollY, 8400);
  assert.equal(target.getBoundingClientRect().height, 10000);
  assert.equal(target.getBoundingClientRect().top, -7400);
  c.intersect(target, false); // Queued before the restore.
  assert.equal(target.classList.contains('dsh-off'), false);
  c.intersect(target, true);
  c.w.scrollTo({ top: Infinity });
  c.intersect(target, false);
  assert.equal(target.classList.contains('dsh-off'), true);
  assert.equal(target.getBoundingClientRect().height, 160);
});
