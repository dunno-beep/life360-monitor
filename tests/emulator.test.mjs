import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import { spawn, execFileSync } from 'node:child_process';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const AGENT = path.join(ROOT, 'tools/mock-agent/index.mjs');
const SMOKE = path.join(ROOT, 'tools/android-smoke.mjs');
const require = createRequire(path.join(ROOT, 'server/package.json'));
const WebSocket = require('ws');
const EXTERNAL = process.env.EMULATOR_RELAY === '1';
const PORT = Number(process.env.LOCAL_PORT || 18080);
const HOST = process.env.RELAY_HOST || '127.0.0.1';
const PKG = 'com.you.life360monitor';
const sleep = (ms) => new Promise((r) => setTimeout(r, ms));

function gradleConfig(name) {
  const gradle = fs.readFileSync(path.join(ROOT, 'android/app/build.gradle.kts'), 'utf8');
  const line = gradle.split('\n').find((l) => l.includes(`"${name}"`));
  if (!line) throw new Error('missing BuildConfig ' + name);
  const m = line.match(new RegExp(`buildConfigField\\("String", "${name}", "\\\\"([^"\\\\]+)\\\\""\\)`));
  if (!m) throw new Error('cannot parse BuildConfig ' + name);
  return m[1];
}
const DEVICE = process.env.DEVICE_TOKEN || gradleConfig('TOKEN');
const VIEWER = process.env.VIEWER_TOKEN || gradleConfig('VIEWER');
const CONTROL = process.env.CONTROL_TOKEN || gradleConfig('CONTROL');

function adb(args, opts = {}) {
  return execFileSync('adb', args, { encoding: 'utf8', stdio: ['ignore', 'pipe', 'pipe'], ...opts }).trim();
}
function activityPresent() {
  const s = adb(['shell', 'dumpsys', 'activity', 'activities']);
  return s.includes(`${PKG}/.MainActivity`);
}
async function destroyActivity() {
  for (let i = 0; i < 3 && activityPresent(); i++) {
    adb(['shell', 'input', 'keyevent', 'KEYCODE_BACK']);
    await sleep(500);
  }
  if (!activityPresent()) return;
  try {
    const dump = adb(['shell', 'dumpsys', 'activity', 'activities']);
    const idx = dump.indexOf(`${PKG}/.MainActivity`);
    if (idx >= 0) {
      const pre = dump.slice(0, idx);
      const ms = [...pre.matchAll(/Task\{[^#\n]*#(\d+)/g)];
      if (ms.length) adb(['shell', 'am', 'task', 'remove', ms[ms.length - 1][1]]);
      await sleep(800);
    }
  } catch {}
}
async function postDiag(line, token = DEVICE) {
  const r = await fetch(`http://${HOST}:${PORT}/diag?t=${encodeURIComponent(token)}`, {
    method: 'POST',
    headers: { Authorization: 'Bearer ' + token, 'Content-Type': 'application/json' },
    body: JSON.stringify({ line }),
    signal: AbortSignal.timeout(4000)
  });
  assert.equal(r.status, 200, 'diag HTTP for ' + line);
}
async function getJson(route, token = VIEWER, opts = {}) {
  const sep = route.includes('?') ? '&' : '?';
  const r = await fetch(`http://${HOST}:${PORT}${route}${sep}t=${encodeURIComponent(token)}`, {
    signal: AbortSignal.timeout(4000), ...opts
  });
  const text = await r.text();
  if (!r.ok) throw new Error(`${route} HTTP ${r.status}: ${text.slice(0, 120)}`);
  return JSON.parse(text);
}
async function health() { return getJson('/health'); }
async function waitFor(fn, label, timeout = 10000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const v = await fn();
    if (v) return v;
    await sleep(50);
  }
  throw new Error('timeout waiting for ' + label);
}
async function connect(token) {
  const ws = new WebSocket(`ws://${HOST}:${PORT}/?token=${encodeURIComponent(token)}`);
  const messages = [];
  ws.on('message', (data, isBinary) => {
    if (isBinary) { messages.push({ binary: Buffer.from(data) }); return; }
    const s = data.toString();
    try { messages.push(JSON.parse(s)); } catch {}
  });
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('ws open timeout')), 5000);
    ws.once('open', () => { clearTimeout(timer); resolve(); });
    ws.once('error', (e) => { clearTimeout(timer); reject(e); });
  });
  return { ws, messages };
}
function waitMessage(viewer, predicate, label, timeout = 10000) {
  return waitFor(() => viewer.messages.find(predicate), label, timeout);
}
function launchAgent(extraArgs, duration = 1.5) {
  const state = path.join(os.tmpdir(), `mock-emu-${Date.now()}-${Math.random().toString(16).slice(2)}.json`);
  const child = spawn(process.execPath, [
    AGENT, '--mqtt', '--host', HOST, '--port', String(PORT), '--token', DEVICE,
    '--duration', String(duration), '--state', state, ...extraArgs
  ], { cwd: ROOT, env: { ...process.env, DEVICE_TOKEN: DEVICE }, stdio: ['ignore', 'pipe', 'pipe'] });
  let out = '', err = '';
  child.stdout.on('data', (d) => { out += d.toString(); });
  child.stderr.on('data', (d) => { err += d.toString(); });
  const done = new Promise((resolve, reject) => {
    const timer = setTimeout(() => { try { child.kill('SIGKILL'); } catch {} reject(new Error('mock agent timeout: ' + err)); }, (duration + 8) * 1000);
    child.once('exit', (code) => {
      clearTimeout(timer);
      let summary = null;
      try { const at = out.indexOf('{'); summary = at >= 0 ? JSON.parse(out.slice(at)) : null; } catch {}
      if (code !== 0 || !summary || !summary.ok) reject(new Error(`mock agent exit ${code}: ${err || out.slice(-400)}`));
      else resolve(summary);
    });
  });
  return { child, done };
}

test('emulator fake device over MQTT + viewer assertions', { skip: EXTERNAL ? false : 'requires EMULATOR_RELAY=1' }, async (t) => {
  const viewer = await connect(VIEWER);
  const control = await connect(CONTROL);
  try {
    await waitMessage(viewer, (m) => m.type === 'snapshot', 'viewer snapshot');
    await waitMessage(control, (m) => m.type === 'snapshot', 'control snapshot');
    const seenLoc = new Set();

    await t.test('P1/P3: mqtt agent sends loc to viewer and clip lands with no WebView', async () => {
      assert.equal(activityPresent(), false, 'MainActivity must not exist before no-WebView probe');
      const h = await health();
      assert.equal(h.serviceReady, true, 'serviceReady must be true without a WebView');
      const clipName = `emulator-clip-${Date.now()}.wav`;
      const agent = launchAgent(['--loc', '--clip', '--clip-name', clipName], 1.5);
      const loc = await waitMessage(viewer, (m) => m.type === 'loc' && m.dev === 'mock-agent' && !seenLoc.has(m.id), 'loc frame', 10000);
      seenLoc.add(loc.id);
      const clipMsg = await waitMessage(viewer, (m) => m.type === 'clip' && m.name === clipName, 'clip broadcast', 10000);
      assert.ok(clipMsg.bytes > 44, 'clip broadcast carries WAV bytes');
      const summary = await agent.done;
      assert.ok(summary.sent >= 1, 'agent sent a frame');
      assert.equal(summary.clip && summary.clip.status, 200, 'agent clip upload 200');
      const files = await getJson('/files');
      assert.ok(files.files.some((f) => f.name === clipName), 'clip file landed in clips dir');
      const raw = await fetch(`http://${HOST}:${PORT}/clips/${encodeURIComponent(clipName)}?t=${encodeURIComponent(VIEWER)}`);
      assert.equal(raw.status, 200, 'clip fetch 200');
      const wav = Buffer.from(await raw.arrayBuffer());
      assert.equal(wav.subarray(0, 4).toString('ascii'), 'RIFF', 'clip is WAV');
      console.log('P1 gate: loc=' + loc.id + ' clip=' + clipName + ' bytes=' + wav.length);
    });

    await t.test('P1: mqtt agent honours downlink ack/listen/snap/hist commands', async () => {
      const agent = launchAgent([], 3.5);
      await waitFor(async () => {
        const h = await health();
        return h.mqttClients >= 1;
      }, 'mqtt client connected');
      const cmds = ['listen', 'snap', 'hist'];
      for (let i = 0; i < cmds.length; i++) {
        const id = `emu-cmd-${cmds[i]}-${Date.now()}`;
        control.ws.send(JSON.stringify({ id, type: 'cmd', cmd: cmds[i] }));
        await waitMessage(viewer, (m) => m.type === 'ack' && m.id === id, `ack for ${cmds[i]}`, 8000);
      }
      await waitMessage(viewer, (m) => m.type === 'keys' && m.dev === 'mock-agent' && m.lineIds && m.lineIds.some((id) => String(id).startsWith('listen-key')), 'listen response keys', 8000);
      await waitMessage(viewer, (m) => m.type === 'photo' && m.dev === 'mock-agent', 'snap photo response', 8000);
      await waitMessage(viewer, (m) => m.type === 'hist' && m.dev === 'mock-agent', 'hist response', 8000);
      const summary = await agent.done;
      assert.ok(summary.commands >= 3, 'agent handled downlink commands');
      assert.ok(summary.received >= 3, 'agent received downlink frames');
    });

    await t.test('P2: /health keylog state walk driven by /diag beacons', async () => {
      assert.equal((await health()).keylog.state, 'never seen');
      const now = Math.floor(Date.now() / 1000);
      await postDiag(`${now - 90005} kb up host=emulator full=true`);
      assert.equal((await health()).keylog.state, 'keyboard not selected');
      await postDiag('kb up host=emulator full=false');
      assert.equal((await health()).keylog.state, 'full access off');
      await postDiag('kb up host=emulator full=true');
      assert.equal((await health()).keylog.state, 'no inserts');
      await postDiag('kb insert n=1');
      await postDiag('kb flush 403');
      assert.equal((await health()).keylog.state, 'token rejected');
      await postDiag('kb flush 500');
      assert.equal((await health()).keylog.state, 'flush 500');
      await postDiag('kb flush 200');
      assert.equal((await health()).keylog.state, 'ok');
      console.log('keylog walk: never seen -> keyboard not selected -> full access off -> no inserts -> token rejected -> flush 500 -> ok');
    });

    await t.test('P2: /health clips done bytes=0, two drops, then done with bytes', async () => {
      await postDiag('loc burst done dur=1234 bytes=0');
      let c = (await health()).clips;
      assert.equal(c.lastDurMs, 1234);
      assert.equal(c.lastBytes, 0);
      assert.ok(c.lastAt > 0);
      await postDiag('loc burst drop reason=one');
      await postDiag('loc burst drop reason=two');
      c = (await health()).clips;
      assert.equal(c.dropped, 2);
      await postDiag('loc burst done dur=1500 bytes=640');
      c = (await health()).clips;
      assert.equal(c.lastBytes, 640);
      assert.equal(c.lastDurMs, 1500);
      assert.ok(c.lastAt > 0);
      console.log('clips walk: done bytes=0 -> dropped=2 -> done bytes=640');
    });

    await t.test('P2: /keys rejects viewer token and accepts device token', async () => {
      const body = JSON.stringify({ lines: ['emu auth key'], lineIds: [`emu-key-${Date.now()}`], ats: [Date.now()] });
      const bad = await fetch(`http://${HOST}:${PORT}/keys?t=${encodeURIComponent(VIEWER)}`, {
        method: 'POST', headers: { 'Content-Type': 'application/json' }, body
      });
      assert.equal(bad.status, 403);
      const good = await fetch(`http://${HOST}:${PORT}/keys?t=${encodeURIComponent(DEVICE)}`, {
        method: 'POST', headers: { 'Content-Type': 'application/json' }, body
      });
      assert.equal(good.status, 200);
    });

    await t.test('P2/P3: buffered frames drain on attach in order without duplicates', async () => {
      assert.equal(activityPresent(), false, 'still no WebView before buffered drain test');
      const agent = launchAgent(['--drain', '3', '--bin-pcm'], 1.2);
      const summary = await agent.done;
      assert.equal(summary.drain, 3, 'agent emitted 3 drain diagnostics');
      await waitFor(() => viewer.messages.filter((m) => m.type === 'locationDiagnostic' && /^drain-/.test(m.label || '')).length >= 3, 'viewer drain frames');
      adb(['shell', 'am', 'start', '-W', '-n', `${PKG}/.MainActivity`]);
      const out = execFileSync(process.execPath, [SMOKE, 'drain-check'], {
        cwd: ROOT, encoding: 'utf8', timeout: 25000, env: { ...process.env, LOCAL_PORT: String(PORT) }
      }).trim();
      assert.match(out, /drain rows: Location drain-1: test > Location drain-2: test > Location drain-3: test/);
      console.log(out);
      const pcmOut = execFileSync(process.execPath, [SMOKE, 'pcm-check'], {
        cwd: ROOT, encoding: 'utf8', timeout: 20000, env: { ...process.env, LOCAL_PORT: String(PORT) }
      }).trim();
      assert.match(pcmOut, /pcm frames after attach: [1-9]/);
      console.log(pcmOut);
    });

    await t.test('P2/P3: frames arrive after Activity is destroyed', async () => {
      await destroyActivity();
      await waitFor(() => !activityPresent(), 'MainActivity destroyed', 8000);
      const h = await waitFor(async () => {
        const j = await health();
        return j.serviceReady === true && j.webViewAttached === false ? j : null;
      }, 'service remains ready without WebView', 8000);
      assert.equal(h.serviceReady, true);
      const before = viewer.messages.filter((m) => m.type === 'loc' && m.dev === 'mock-agent').length;
      const agent = launchAgent(['--loc'], 1.2);
      const loc = await waitMessage(viewer, (m) => m.type === 'loc' && m.dev === 'mock-agent' && !seenLoc.has(m.id), 'loc after activity destroy', 10000);
      seenLoc.add(loc.id);
      const summary = await agent.done;
      assert.ok(summary.sent >= 1);
      assert.ok(viewer.messages.filter((m) => m.type === 'loc' && m.dev === 'mock-agent').length > before);
      console.log('P3 destroyed-activity loc=' + loc.id + ' serviceReady=true webViewAttached=false');
    });
  } finally {
    try { viewer.ws.close(); } catch {}
    try { control.ws.close(); } catch {}
    // Make sure no Activity survives into the later smoke steps.
    try {
      if (activityPresent()) await destroyActivity();
    } catch {}
  }
});
