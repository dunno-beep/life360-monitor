import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

const html = fs.readFileSync(new URL('../server/public/index.html', import.meta.url), 'utf8');
const m = html.match(/\/\* l360-testable-begin \*\/([\s\S]*?)\/\* l360-testable-end \*\//);
assert.ok(m, 'testable block markers missing in index.html');

function load(overrides = {}) {
  const sandbox = {
    location: { protocol: 'http:', host: '127.0.0.1:8080' },
    state: { clips: [], alerts: [], log: [], shots: [], devs: [], sel: '*' },
    trim() {}, persist() {}, renderClips() {}, renderAlerts() {}, renderLog() {},
    paintListen() {}, setStatus() {}, lsGet(k, d) { return d; }, lsSet() {},
    document: { getElementById() { return null; }, querySelectorAll() { return []; } },
    window: {}, navigator: { userAgent: '' }, setTimeout, clearTimeout, setInterval, clearInterval,
    console,
    ...overrides
  };
  vm.createContext(sandbox);
  vm.runInContext(m[1], sandbox);
  return sandbox;
}

test('dashboard uses a real WebSocket for http origin even with Android bridge present', () => {
  const instances = [];
  class FakeWebSocket {
    constructor(url) { this.url = url; this.readyState = 0; instances.push(this); }
    send() {}
    close() {}
  }
  const sandbox = load({
    window: { Android: { send() {}, token() { return 'DEV'; }, checkUpdate() { this.called = true; } } },
    WebSocket: FakeWebSocket
  });
  assert.equal(instances.length, 1, 'a real WebSocket should be constructed');
  assert.equal(instances[0].url, 'ws://127.0.0.1:8080/?token=DEV');
  assert.notEqual(sandbox.ws, undefined);
  assert.equal(sandbox.ws.readyState, 0, 'must not use fake readyState=1 bridge stub over http');
});

test('relayStateFrom stays connecting without status and bridge file origin seeds connected', () => {
  const noToken = load({ window: {}, location: { protocol: 'http:', host: '127.0.0.1:8080' }, WebSocket: undefined, prompt: () => '' });
  assert.equal(noToken.relayStateFrom(1, ''), 'connecting');

  const instances = [];
  class FakeWebSocket {
    constructor(url) { this.url = url; this.readyState = 0; instances.push(this); }
    send() {} close() {}
  }
  const bridge = load({
    window: { Android: { send() {}, token() { return 'DEV'; } } },
    location: { protocol: 'file:', host: '' },
    WebSocket: FakeWebSocket
  });
  assert.equal(instances.length, 0, 'bridge file origin must not open a real WebSocket');
  assert.equal(bridge.relayStateFrom(1, bridge.lastRelayStatus), 'connected');
});

test('update with Android present over http and no checkUpdate navigates to releases', () => {
  const btn = { onclick: null, textContent: '', click() { if (this.onclick) this.onclick(); } };
  const sandbox = load({
    window: { Android: { send() {}, token() { return 'DEV'; } } },
    WebSocket: class { constructor() { this.readyState = 0; } send() {} close() {} },
    document: { getElementById(id) { return id === 'update' ? btn : null; }, querySelectorAll() { return []; } }
  });
  assert.equal(typeof btn.onclick, 'function', 'update button handler should be installed');
  btn.click();
  assert.equal(sandbox.location.href, 'https://github.com/dunno-beep/life360-monitor/releases/latest');
});
