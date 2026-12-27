#!/usr/bin/env node
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';
import { execFileSync } from 'node:child_process';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const require = createRequire(path.join(ROOT, 'server', 'package.json'));
const { WebSocket } = require('ws');
const PKG = 'com.you.life360monitor';
const LOCAL_PORT = Number(process.env.LOCAL_PORT || 18080);
const CDP_PORT = Number(process.env.CDP_PORT || 9222);
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function buildConfig(name) {
  const gradle = fs.readFileSync(path.join(ROOT, 'android', 'app', 'build.gradle.kts'), 'utf8');
  const line = gradle.split('\n').find((l) => l.includes(`"${name}"`));
  if (!line) throw new Error('missing BuildConfig ' + name);
  const m = line.match(new RegExp(`buildConfigField\\("String", "${name}", "\\\\"([^"\\\\]+)\\\\""\\)`));
  if (!m) throw new Error('cannot parse BuildConfig ' + name);
  return m[1];
}

async function health() {
  const token = buildConfig('VIEWER');
  const r = await fetch(`http://127.0.0.1:${LOCAL_PORT}/health?t=${encodeURIComponent(token)}`, {
    signal: AbortSignal.timeout(1500)
  });
  if (!r.ok) throw new Error('health HTTP ' + r.status);
  const j = await r.json();
  if (!j || j.ok !== true) throw new Error('health not ok: ' + JSON.stringify(j).slice(0, 160));
  if (!(Number(j.foregroundServiceType) > 0)) throw new Error('foregroundServiceType missing or zero: ' + JSON.stringify(j).slice(0, 160));
  return j;
}

async function postJson(route, body, token) {
  const r = await fetch(`http://127.0.0.1:${LOCAL_PORT}${route}`, {
    method: 'POST',
    headers: {
      Authorization: 'Bearer ' + token,
      'Content-Type': 'application/json'
    },
    body: JSON.stringify(body),
    signal: AbortSignal.timeout(4000)
  });
  if (!r.ok) throw new Error(`${route} HTTP ${r.status}: ${(await r.text()).slice(0, 160)}`);
}

function adb(args, opts = {}) {
  return execFileSync('adb', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], ...opts }).trim();
}

function ensureWebViewForward() {
  const pid = adb(['shell', 'pidof', PKG]).split(/\s+/)[0];
  if (!pid) throw new Error('app process is not running');
  adb(['forward', `tcp:${CDP_PORT}`, `localabstract:webview_devtools_remote_${pid}`]);
}

async function pageTarget() {
  ensureWebViewForward();
  let last = '';
  for (let i = 0; i < 40; i++) {
    try {
      const list = await fetch(`http://127.0.0.1:${CDP_PORT}/json`, { signal: AbortSignal.timeout(1500) }).then((r) => r.json());
      const page = list.find((t) => t.type === 'page' && /index\.html/.test(t.url || '')) || list.find((t) => t.type === 'page');
      if (page && page.webSocketDebuggerUrl) return page;
      last = 'no page target in /json';
    } catch (e) {
      last = e.message;
    }
    await sleep(250);
  }
  throw new Error('WebView devtools target unavailable: ' + last);
}

async function openCdp() {
  const target = await pageTarget();
  const ws = new WebSocket(target.webSocketDebuggerUrl, { perMessageDeflate: false });
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('CDP open timeout')), 5000);
    ws.once('open', () => { clearTimeout(timer); resolve(); });
    ws.once('error', (e) => { clearTimeout(timer); reject(e); });
  });
  let nextId = 0;
  const pending = new Map();
  ws.on('message', (buf) => {
    let m;
    try { m = JSON.parse(buf.toString()); } catch { return; }
    if (!m.id || !pending.has(m.id)) return;
    const p = pending.get(m.id);
    pending.delete(m.id);
    clearTimeout(p.timer);
    if (m.error) p.reject(new Error(m.error.message || JSON.stringify(m.error)));
    else p.resolve(m.result);
  });
  ws.on('close', () => {
    for (const p of pending.values()) {
      clearTimeout(p.timer);
      p.reject(new Error('CDP connection closed'));
    }
    pending.clear();
  });
  const send = (method, params = {}, timeoutMs = 5000) => new Promise((resolve, reject) => {
    const id = ++nextId;
    const timer = setTimeout(() => { pending.delete(id); reject(new Error('CDP timeout ' + method)); }, timeoutMs);
    pending.set(id, { resolve, reject, timer });
    ws.send(JSON.stringify({ id, method, params }));
  });
  const evaluate = async (expression) => {
    const r = await send('Runtime.evaluate', { expression, returnByValue: true, awaitPromise: true, userGesture: true });
    if (r && r.exceptionDetails) {
      const detail = r.exceptionDetails.exception?.description || r.exceptionDetails.text || 'evaluation exception';
      throw new Error(detail.slice(0, 300));
    }
    return r?.result?.value;
  };
  const close = () => { try { ws.close(); } catch {} };
  return { send, evaluate, close };
}

async function withCdp(fn) {
  const cdp = await openCdp();
  try {
    return await fn(cdp);
  } finally {
    cdp.close();
  }
}

async function waitReady(timeoutMs = 8000) {
  const end = Date.now() + timeoutMs;
  let last = '';
  while (Date.now() < end) {
    try {
      const state = await withCdp((c) => c.evaluate(`(function(){
        var tabs=document.querySelector('#tabs');
        return {
          ok: !!tabs && tabs.children.length >= 5 &&
            !!document.querySelector('#clips') &&
            !!document.querySelector('#pane-keylog') && !!document.getElementById('keyList') &&
            !!document.getElementById('keySummary'),
          ready: document.readyState, title: document.title,
          tabs: tabs ? tabs.children.length : 0
        };
      })()`));
      if (state && state.ok) return;
      last = JSON.stringify(state);
    } catch (e) {
      last = e.message;
    }
    await sleep(250);
  }
  throw new Error('dashboard did not render: ' + last);
}

async function waitEval(testExpr, check, label, timeoutMs = 8000) {
  const end = Date.now() + timeoutMs;
  let last;
  while (Date.now() < end) {
    try {
      const value = await withCdp((c) => c.evaluate(testExpr));
      if (check(value)) return value;
      last = JSON.stringify(value);
    } catch (e) {
      last = e.message;
    }
    await sleep(250);
  }
  throw new Error(`${label} timed out; last=${String(last).slice(0, 300)}`);
}

function smokeWavBase64(seconds = 1) {
  const rate = 16000;
  const samples = rate * seconds;
  const dataBytes = samples * 2;
  const b = Buffer.alloc(44 + dataBytes);
  b.write('RIFF', 0, 'ascii');
  b.writeUInt32LE(36 + dataBytes, 4);
  b.write('WAVE', 8, 'ascii');
  b.write('fmt ', 12, 'ascii');
  b.writeUInt32LE(16, 16);
  b.writeUInt16LE(1, 20);
  b.writeUInt16LE(1, 22);
  b.writeUInt32LE(rate, 24);
  b.writeUInt32LE(rate * 2, 28);
  b.writeUInt16LE(2, 32);
  b.writeUInt16LE(16, 34);
  b.write('data', 36, 'ascii');
  b.writeUInt32LE(dataBytes, 40);
  for (let i = 0; i < samples; i++) {
    const v = Math.round(Math.sin((2 * Math.PI * 440 * i) / rate) * 3000);
    b.writeInt16LE(v, 44 + i * 2);
  }
  return b.toString('base64');
}

async function cmdHealth() {
  const h = await health();
  console.log(`health ok service_bound=true device=${!!h.device} viewers=${h.viewers}`);
}

async function cmdDashboardReady() {
  await waitReady(10000);
  console.log('dashboard rendered: tabs/clips/log present');
}

async function cmdSeedKeylog() {
  await waitReady(8000);
  const now = Date.now();
  const rows = [
    { text: 'smoke-oldest', id: `smoke-old-${now}`, at: now - 2000 },
    { text: 'smoke-middle', id: `smoke-mid-${now}`, at: now - 1000 },
    { text: 'smoke-newest', id: `smoke-new-${now}`, at: now }
  ];
  await postJson('/keys', {
    lines: rows.map((r) => r.text),
    lineIds: rows.map((r) => r.id),
    ats: rows.map((r) => r.at),
    sessions: rows.map(() => 'smoke')
  }, buildConfig('TOKEN'));
  const expected = ['smoke-newest', 'smoke-middle', 'smoke-oldest'];
  const got = await waitEval(
    `Array.from(document.querySelectorAll('#keyList .ktext')).map(function(n){return n.textContent.trim();})`,
    (v) => Array.isArray(v) && JSON.stringify(v) === JSON.stringify(expected),
    'keylog newest-first rows'
  );
  if (new Set(got).size !== got.length) throw new Error('duplicate keylog rows: ' + JSON.stringify(got));
  console.log('keylog order: ' + got.join(' > '));
}

async function cmdSeedClipsPlay() {
  await waitReady(8000);
  const wav = smokeWavBase64(1);
  const now = Date.now();
  const clips = [1, 2, 3].map((i) => ({
    type: 'clip', name: `smoke-clip-${i}.wav`, seconds: 1, b64: wav,
    at: now - i * 1000, session: 'smoke', dev: 'emulator'
  }));
  const count = await withCdp((c) => c.evaluate(`(function(){
    var clips=${JSON.stringify(clips)};
    clips.forEach(function(x){ handle(x); });
    renderClips();
    return document.querySelectorAll('#clips .cliprow').length;
  })()`));
  if (count !== 3) throw new Error('expected 3 clip rows, got ' + count);
  const status = await withCdp((c) => c.evaluate(`(function(){
    var rows=document.querySelectorAll('#clips .cliprow');
    var btn=Array.from(rows[0].querySelectorAll('button')).find(function(b){return b.textContent==='Play';});
    if(!btn) throw new Error('Play button missing');
    btn.click();
    return document.getElementById('status').textContent;
  })()`));
  if (!/^Playing /.test(String(status))) throw new Error('playback did not start: status=' + status);
  console.log('three clips seeded; play status=' + status);
  // Let the dashboard's debounced IndexedDB persist settle before refresh assertions.
  await sleep(1500);
}

async function reloadOnce() {
  const cdp = await openCdp();
  try {
    await cdp.send('Page.enable');
    try { await cdp.send('Page.reload', { ignoreCache: true }, 3000); } catch {}
  } finally {
    cdp.close();
  }
  await sleep(1200);
  await waitReady(10000);
}

async function cmdPcmCheck() {
  await waitReady(8000);
  const n = await waitEval(
    `Number(window.pcmFrames || 0)`,
    (v) => typeof v === 'number' && v > 0,
    'pcm frames after attach',
    8000
  );
  console.log('pcm frames after attach: ' + n);
}

async function cmdDrainCheck() {
  await waitReady(8000);
  const expected = [
    'Location drain-1: test',
    'Location drain-2: test',
    'Location drain-3: test'
  ];
  const result = await waitEval(
    `(function(){
      var log = (window.state && Array.isArray(window.state.log)) ? window.state.log : [];
      return log.map(function(l){ return String(l && l.text || ''); })
        .filter(function(t){ return t.indexOf('Location drain-') === 0; });
    })()`,
    (v) => Array.isArray(v) && v.length >= 3,
    'buffered drain rows',
    8000
  );
  if (JSON.stringify(result) !== JSON.stringify(expected)) {
    throw new Error('buffered drain order/duplicates wrong: ' + JSON.stringify(result));
  }
  console.log('drain rows: ' + result.join(' > '));
}

async function cmdRefreshTwice() {
  await reloadOnce();
  await reloadOnce();
  const expectedKeys = ['smoke-newest', 'smoke-middle', 'smoke-oldest'];
  const result = await waitEval(
    `(function(){
      return {
        keys: Array.from(document.querySelectorAll('#keyList .ktext')).map(function(n){return n.textContent.trim();}),
        clips: Array.from(document.querySelectorAll('#clips .cliprow')).map(function(r){return r.dataset.clip || '';})
      };
    })()`,
    (v) => v && Array.isArray(v.keys) && v.keys.length >= 3 && Array.isArray(v.clips) && v.clips.length >= 3,
    'post-refresh rows',
    8000
  );
  if (result.keys.length !== 3 || new Set(result.keys).size !== 3 ||
      JSON.stringify(result.keys) !== JSON.stringify(expectedKeys)) {
    throw new Error('duplicate/unexpected keylog rows after refreshes: ' + JSON.stringify(result.keys));
  }
  const expectedClips = ['smoke-clip-1.wav', 'smoke-clip-2.wav', 'smoke-clip-3.wav'];
  if (result.clips.length !== 3 || new Set(result.clips).size !== 3 ||
      JSON.stringify([...result.clips].sort()) !== JSON.stringify([...expectedClips].sort())) {
    throw new Error('duplicate/unexpected clip rows after refreshes: ' + JSON.stringify(result.clips));
  }
  console.log(`two refreshes: keys=${result.keys.length} clips=${result.clips.length}`);
}

const commands = {
  health: cmdHealth,
  'dashboard-ready': cmdDashboardReady,
  'seed-keylog': cmdSeedKeylog,
  'seed-clips-play': cmdSeedClipsPlay,
  'drain-check': cmdDrainCheck,
  'pcm-check': cmdPcmCheck,
  'refresh-twice': cmdRefreshTwice
};

const cmd = process.argv[2];
if (!cmd || !commands[cmd]) {
  console.error('usage: node tools/android-smoke.mjs <health|dashboard-ready|seed-keylog|seed-clips-play|drain-check|pcm-check|refresh-twice>');
  process.exit(2);
}
commands[cmd]().then(() => process.exit(0)).catch((e) => {
  console.error(e && e.message ? e.message : String(e));
  process.exit(1);
});
