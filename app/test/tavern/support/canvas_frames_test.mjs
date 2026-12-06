// Run the generated canvas and its bridge. Each front end has a separate
// vm global; the fixture delivers DOMContentLoaded and pagehide explicitly.
import assert from 'node:assert/strict';
import { readFileSync } from 'node:fs';
import test from 'node:test';
import vm from 'node:vm';

const html = readFileSync(process.env.DSH_CANVAS_FRAMES_PAGE, 'utf8');
const tag = '<script nonce="n0nce">';
const script = html.slice(html.lastIndexOf(tag) + tag.length, html.lastIndexOf('</script></body>'));
const turn = () => new Promise((resolve) => setTimeout(resolve, 0));

function canvas() {
  const messages = Array.from({ length: 5 }, (_, id) => ({
    ref: { chatId: 'chat', nodeId: 'node-' + id }, messageId: id,
    name: '角色', role: 'assistant', message: '正文' + id, data: { stat_data: { text: '楼' + id, flags: [id] } },
  }));
  const chat = { children: [], addEventListener() {}, querySelectorAll: () => [] };
  const host = {
    setTimeout, clearTimeout, addEventListener() {}, scrollTo() {},
    document: { body: {}, documentElement: {}, getElementById: () => chat, querySelectorAll: () => [] },
    IntersectionObserver: class {}, MutationObserver: class { observe() {} },
    customElements: { get: () => true },
    getComputedStyle: () => ({ getPropertyValue: () => '', fontSize: '16px', lineHeight: '24px', fontFamily: 'sans-serif' }),
    DshTavern: { postMessage(raw) {
      const call = JSON.parse(raw);
      if (call.type !== 'call') return;
      const result = call.method === 'snapshot' ? { lastSeq: 0, pathRevision: 'r1', messages,
        variables: ['global', 'character', 'chat'].map((scope) => ({
          target: { scope }, value: { stat_data: { [scope]: true, flags: [scope] } },
        })),
      } : {};
      queueMicrotask(() => host.dsh.answer({ id: call.id, ok: true, result }));
    } },
  };
  host.window = host;
  vm.runInNewContext(script, host);
  host.dsh.setPersonas({ list: [{ id: 'persona', name: '读者' }], current: 'persona' });
  host.dsh.render([]);
  return { host, messages };
}

function front(host, id, view = {}) {
  const app = { textContent: '' }, spinner = { hidden: false };
  const doc = Object.assign(new EventTarget(), {
    readyState: 'loading',
    head: { insertBefore() {} }, body: { scrollHeight: 64, getBoundingClientRect: () => ({ bottom: 64 }) },
    createElement: () => ({}), querySelectorAll: () => [], getElementById: (key) => key === 'app' ? app : spinner,
  });
  const message = {
    isConnected: true, dataset: { node: 'node-' + id },
    classList: { contains: (key) => key === 'mes' }, getAttribute: () => String(id),
  };
  const frame = {
    ownerDocument: host.document, parentNode: message, isConnected: true,
    hasAttribute: (key) => key === 'data-dsh-message', dataset: { dshMessage: '0' }, style: {},
  };
  const events = new EventTarget();
  const child = { document: doc, frameElement: frame, parent: host, scrollY: 0, setTimeout,
    addEventListener: events.addEventListener.bind(events), ...view };
  child.window = child;
  vm.createContext(child);
  host.dsh.openFront(child);
  return { doc, events, child, frame, app, spinner };
}

test('five independent front ends read and update their own floor after ready, a timer and a Promise', async () => {
  const { host, messages } = canvas();
  await host.waitGlobalInitialized('Mvu');
  const rows = messages.map((_, i) => front(host, i));
  const card = `
    const app=document.getElementById('app'), spinner=document.getElementById('loading');
    function draw(){
      const floor=getCurrentMessageId(), scope={type:'message',message_id:floor};
      app.textContent=[getIframeName(),TavernHelper.getVariables(scope).stat_data.text,
        Mvu.getMvuData(scope).stat_data.text,Mvu.getCurrentMvuData().stat_data.text].join('|');
      spinner.hidden=true;
    }
    document.addEventListener('DOMContentLoaded',()=>setTimeout(()=>Promise.resolve().then(draw),0));
    getContext().eventSource.on('st-changed',draw);
    TavernHelper.eventOn('changed',draw);
  `;
  for (const row of rows) {
    vm.runInContext(card, row.child);
    row.doc.dispatchEvent(new Event('DOMContentLoaded'));
  }
  await turn();
  function expected(id, text) { return ['TH-message--' + id + '--0', text, text, text].join('|'); }
  for (const [id, row] of rows.entries()) {
    assert.equal(row.app.textContent, expected(id, '楼' + id));
    assert.equal(row.spinner.hidden, true);
    assert.equal(row.frame.style.height, '64px');
    const w = row.child, combined = w.TavernHelper.getAllVariables();
    assert.deepEqual(JSON.parse(JSON.stringify(combined.stat_data)), {
      global: true, character: true, chat: true, text: '楼' + id, flags: [id],
    });
    combined.stat_data.text = 'local';
    assert.equal(w.getAllVariables().stat_data.text, '楼' + id);
    assert.equal(w.name1, '读者');
    assert.equal(w.name2, host.SillyTavern.name2);
    assert.equal(w.getContext(), w.SillyTavern.getContext());
    assert.equal(w.getContext().chat[id].mes, '正文' + id);
    assert.equal(w.getChatMessages(id)[0].message, '正文' + id);
  }
  rows[1].events.dispatchEvent(new Event('pagehide'));
  host.dsh.scripts.deliver({ kind: 'cache', seq: 1, delta: {
    baseRevision: 'r1', newRevision: 'r1', variables: messages.map((m) => ({
      target: { scope: 'message', messageRef: m.ref }, value: { stat_data: { text: '更新' + m.messageId } },
    })),
  } });
  await host.eventEmit('changed');
  await host.eventEmit('st-changed');
  for (const [id, row] of rows.entries()) {
    assert.equal(row.app.textContent, expected(id, (id === 1 ? '楼' : '更新') + id));
  }
});

test('growing front ends keep a bottom reader attached and leave a reader of earlier rows alone', async () => {
  const { host } = canvas();
  await host.waitGlobalInitialized('Mvu');
  host.innerHeight = 600;
  host.scrollY = 400;
  host.scrollTo = (x, y) => { const top = typeof x === 'object' ? x.top : y; host.scrollY = Math.max(0, top - host.innerHeight); };
  let resize;
  const { doc, frame } = front(host, 4, {
    ResizeObserver: class { constructor(callback) { resize = callback; } observe() {} },
    requestAnimationFrame: (fn) => fn(),
  });
  Object.defineProperty(host.document.body, 'scrollHeight', {
    get: () => 936 + (parseFloat(frame.style.height) || 64),
  });
  doc.dispatchEvent(new Event('DOMContentLoaded'));
  doc.body.scrollHeight = 640;
  resize();
  assert.equal(host.scrollY, 976);
  host.scrollY = 100;
  doc.body.scrollHeight = 840;
  resize();
  assert.equal(host.scrollY, 100);
});

test('jQuery selectors and ready handlers stay in each real frame', { skip: !process.env.CHROME_BIN }, async () => {
  const { checkBrowser } = await import('./canvas_frames_browser.mjs');
  await checkBrowser(html, process.env.CHROME_BIN);
});

test('a recycled frame drops its pending global waits while the host and live frame still receive the value', async () => {
  const { host } = canvas();
  const result = (promise) => promise.then((value) => ['ok', value], (error) => ['error', error.code]);
  const name = 'LaterFrontConfig';
  const hostWait = result(host.waitGlobalInitialized(name));
  const live = front(host, 0);
  const liveWait = result(live.child.waitGlobalInitialized(name));
  const retired = [];
  for (let i = 0; i < 40; i++) {
    const { child, events } = front(host, i);
    retired.push(result(child.waitGlobalInitialized(name)));
    retired.push(result(child.TavernHelper.waitGlobalInitialized(name)));
    retired.push(result(child.dsh.scripts.waitGlobalInitialized(name)));
    events.dispatchEvent(new Event('pagehide'));
  }
  host.initializeGlobal(name, 42);
  assert.deepEqual(await hostWait, ['ok', 42]);
  assert.deepEqual(await liveWait, ['ok', 42]);
  assert.deepEqual(await Promise.all(retired), Array.from({ length: 120 }, () => ['error', 'noContext']));
});

test('replacing a script under the same key cancels only that instance’s global waits', async () => {
  const { host } = canvas();
  const children = [];
  host.document.createElement = (tag) => {
    if (tag !== 'iframe') return { style: { setProperty() {} }, querySelectorAll: () => [] };
    const child = { document: { createElement: () => ({}), head: { appendChild() {} } } };
    child.window = child;
    vm.createContext(child);
    children.push(child);
    return { contentWindow: child, dataset: {}, style: {}, setAttribute() {}, remove() {} };
  };
  host.document.body.appendChild = (node) => { if (node.contentWindow) node.onload(); };
  const script = (content) => ({
    key: 'card/theme', id: 'theme', name: 'Theme', owner: { kind: 'character', scriptId: 'theme' },
    content, buttonList: [],
  });
  host.dsh.setScripts([script('first')]);
  await turn();
  assert.equal(children.length, 1);
  const watch = (child, n, name) => vm.runInContext(
    `Promise.all([waitGlobalInitialized, TavernHelper.waitGlobalInitialized, dsh.scripts.waitGlobalInitialized]
      .map((wait) => Promise.resolve(${JSON.stringify(name)}).then(wait).then(v => v, error => error.code)))`,
    child, { filename: 'dsh-script-' + n + '.js' },
  );
  children[0].TavernHelper.cardProperty = 7;
  assert.equal(host.TavernHelper.cardProperty, 7);
  host.dsh.scripts.anotherProperty = 8;
  assert.equal(children[0].dsh.scripts.anotherProperty, 8);
  const old = watch(children[0], 0, 'LaterScriptConfig');
  await turn();
  host.dsh.setScripts([script('second')]);
  await turn();
  assert.equal(children.length, 2);
  const next = watch(children[1], 1, 'LaterScriptConfig');
  host.initializeGlobal('LaterScriptConfig', 'fresh');
  assert.deepEqual(Array.from(await old), ['noContext', 'noContext', 'noContext']);
  assert.deepEqual(Array.from(await next), ['fresh', 'fresh', 'fresh']);
  assert.deepEqual(Array.from(await watch(children[0], 0, 'LaterScriptConfig')), ['noContext', 'noContext', 'noContext']);
});
