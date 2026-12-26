import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import fs from 'node:fs';
import net from 'node:net';
import os from 'node:os';
import path from 'node:path';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import { createRequire } from 'node:module';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const SERVER_DIR = path.join(ROOT, 'server');
const require = createRequire(path.join(SERVER_DIR, 'package.json'));
const WebSocket = require('ws');

const DEVICE = 'testdevice' + crypto.randomBytes(12).toString('hex');
const VIEWER = 'testviewer' + crypto.randomBytes(12).toString('hex');
const CONTROL = 'testcontrol' + crypto.randomBytes(12).toString('hex');
const MASTER = crypto.createHash('sha256').update(DEVICE).digest();

function derive(dir, n) {
  const salt = Buffer.alloc(9);
  salt[0] = dir;
  salt.writeBigUInt64BE(BigInt(n), 1);
  return Buffer.from(crypto.hkdfSync('sha256', MASTER, salt, 'l360.v2', 32));
}

function seal(dir, n, obj) {
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', derive(dir, n), iv);
  const ct = Buffer.concat([c.update(JSON.stringify(obj)), c.final()]);
  const head = Buffer.alloc(9);
  head[0] = dir;
  head.writeBigUInt64BE(BigInt(n), 1);
  return Buffer.concat([head, iv, ct, c.getAuthTag()]).toString('base64');
}

function sealBinary(dir, n, bytes) {
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', derive(dir, n), iv);
  const ct = Buffer.concat([c.update(bytes), c.final()]);
  const head = Buffer.alloc(9);
  head[0] = dir;
  head.writeBigUInt64BE(BigInt(n), 1);
  return Buffer.concat([head, iv, ct, c.getAuthTag()]);
}

function open(b64) {
  const b = Buffer.from(b64, 'base64');
  const dir = b[0];
  const n = b.readBigUInt64BE(1);
  const iv = b.subarray(9, 21);
  const tag = b.subarray(b.length - 16);
  const ct = b.subarray(21, b.length - 16);
  const d = crypto.createDecipheriv('aes-256-gcm', derive(dir, n), iv);
  d.setAuthTag(tag);
  return JSON.parse(Buffer.concat([d.update(ct), d.final()]).toString());
}

function sealClip(name, bytes) {
  const key = Buffer.from(crypto.hkdfSync('sha256', MASTER, Buffer.from('clip:' + name), 'l360.clip', 32));
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', key, iv);
  return Buffer.concat([iv, c.update(bytes), c.final(), c.getAuthTag()]);
}

function makeWav(data = Buffer.alloc(640, 7)) {
  const b = Buffer.alloc(44 + data.length);
  b.write('RIFF', 0, 'ascii'); b.writeUInt32LE(36 + data.length, 4);
  b.write('WAVE', 8, 'ascii'); b.write('fmt ', 12, 'ascii');
  b.writeUInt32LE(16, 16); b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22);
  b.writeUInt32LE(16000, 24); b.writeUInt32LE(32000, 28);
  b.writeUInt16LE(2, 32); b.writeUInt16LE(16, 34);
  b.write('data', 36, 'ascii'); b.writeUInt32LE(data.length, 40);
  data.copy(b, 44);
  return b;
}

function makeJpeg(extra = Buffer.from([1, 2, 3, 4])) {
  return Buffer.concat([Buffer.from([0xff, 0xd8, 0xff, 0xe0]), extra, Buffer.from([0xff, 0xd9])]);
}

function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.once('error', reject);
    s.listen(0, '127.0.0.1', () => {
      const port = s.address().port;
      s.close(() => resolve(port));
    });
  });
}

async function startRelay(dirs) {
  const port = await freePort();
  const proc = spawn(process.execPath, ['server.js'], {
    cwd: SERVER_DIR,
    env: {
      ...process.env,
      HOST: '127.0.0.1',
      PORT: String(port),
      DEVICE_TOKEN: DEVICE,
      VIEWER_TOKEN: VIEWER,
      CONTROL_TOKEN: CONTROL,
      CLIP_DIR: dirs.clips,
      STATE_FILE: dirs.state,
      NTFY: '',
      MQTT_DISABLED: '1'
    },
    stdio: ['ignore', 'pipe', 'pipe']
  });
  let stderr = '';
  proc.stderr.on('data', d => { stderr += d.toString(); });
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('relay start timeout: ' + stderr)), 8000);
    const onData = (d) => {
      if (d.toString().includes('relay on')) { clearTimeout(timer); proc.stdout.off('data', onData); resolve(); }
    };
    proc.stdout.on('data', onData);
    proc.once('exit', code => { clearTimeout(timer); reject(new Error('relay exited ' + code + ': ' + stderr)); });
  });
  return {
    port,
    proc,
    async stop() {
      if (proc.exitCode !== null) return;
      const exited = new Promise(resolve => proc.once('exit', resolve));
      proc.kill('SIGTERM');
      await Promise.race([exited, new Promise(r => setTimeout(r, 3000))]);
      if (proc.exitCode === null) proc.kill('SIGKILL');
    }
  };
}

async function connect(port, token) {
  const ws = new WebSocket(`ws://127.0.0.1:${port}/?token=${token}`);
  const messages = [];
  ws.on('message', (data, isBinary) => {
    if (isBinary) { messages.push({ binary: Buffer.from(data) }); return; }
    const s = data.toString();
    try { messages.push(JSON.parse(s)); return; } catch {}
    try { messages.push(open(s)); } catch {}
  });
  await new Promise((resolve, reject) => {
    ws.once('open', resolve);
    ws.once('error', reject);
  });
  return { ws, messages };
}

async function waitFor(fn, label, timeout = 4000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const v = fn();
    if (v) return v;
    await new Promise(r => setTimeout(r, 20));
  }
  throw new Error('timeout waiting for ' + label);
}

async function health(port) {
  const r = await fetch(`http://127.0.0.1:${port}/health`, { headers: { Authorization: 'Bearer ' + VIEWER } });
  assert.equal(r.status, 200);
  return r.json();
}

function tmpDirs() {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'l360-relay-'));
  return { base, clips: path.join(base, 'clips'), state: path.join(base, 'state.json') };
}

test('relay restores clips, disk orphans, settings, and counters after restart', async () => {
  const dirs = tmpDirs();
  const wav = makeWav(Buffer.alloc(60, 7));
  let relay = await startRelay(dirs);
  try {
    const up = await fetch(`http://127.0.0.1:${relay.port}/upload?name=clip-one.wav&seconds=2.5&session=s1`, {
      method: 'POST', headers: { Authorization: 'Bearer ' + DEVICE, 'Content-Type': 'application/octet-stream' }, body: sealClip('clip-one.wav', wav)
    });
    assert.equal(up.status, 200);

    const viewer = await connect(relay.port, VIEWER);
    const snap = await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'viewer snapshot');
    assert.equal(snap.clips.length, 1);
    assert.equal(snap.clips[0].name, 'clip-one.wav');
    assert.equal(snap.clips[0].session, 's1');
    assert.equal(snap.clips[0].seconds, 2.5);
    assert.match(snap.clips[0].url, /^\/clips\/clip-one\.wav\?t=/);

    const control = await connect(relay.port, CONTROL);
    control.ws.send(JSON.stringify({ type: 'settings', values: { mic: true }, micMode: 'always', clipRetentionDays: 14 }));
    await new Promise(r => setTimeout(r, 100));
    const h = await health(relay.port);
    assert.equal(h.settings.mic, true);
    assert.equal(h.settings.micMode, 'always');
    assert.equal(h.settings.clipRetentionDays, 14);

    viewer.ws.close(); control.ws.close();
    await relay.stop();

    const orphan = makeWav(Buffer.alloc(31980, 3));
    fs.writeFileSync(path.join(dirs.clips, 'orphan.wav'), orphan);

    relay = await startRelay(dirs);
    const viewer2 = await connect(relay.port, VIEWER);
    const snap2 = await waitFor(() => viewer2.messages.find(m => m.type === 'snapshot'), 'viewer snapshot after restart');
    assert.deepEqual(snap2.clips.map(c => c.name).sort(), ['clip-one.wav', 'orphan.wav']);
    assert.equal(snap2.clips.find(c => c.name === 'clip-one.wav').session, 's1');
    assert.equal(snap2.settings.mic, true);
    assert.equal(snap2.settings.micMode, 'always');
    assert.equal(snap2.settings.clipRetentionDays, 14);

    const clipRes = await fetch(`http://127.0.0.1:${relay.port}${snap2.clips.find(c => c.name === 'clip-one.wav').url}`);
    assert.equal(clipRes.status, 200);
    assert.deepEqual(Buffer.from(await clipRes.arrayBuffer()), wav);
    viewer2.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});

test('device acks, rejects duplicate ids, survives reconnect, and persists replay counters', async () => {
  const dirs = tmpDirs();
  let relay = await startRelay(dirs);
  try {
    let device = await connect(relay.port, DEVICE);
    const viewer = await connect(relay.port, VIEWER);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');

    let n = BigInt(Date.now()) * 1000n + 1n;
    const alert = (id, title) => seal(0, n, {
      type: 'alert', id, proto: 2, dev: 'iphone-test', title, reason: 'because',
      feature: 'batteryState', ok: true, at: Math.floor(Date.now() / 1000)
    });

    device.ws.send(alert('m1', 'first'));
    const ack1 = await waitFor(() => device.messages.map(m => m.type === 'alert' ? null : m)
      .find(m => m && m.type === 'ack' && m.id === 'm1'), 'ack m1');
    assert.equal(ack1.id, 'm1');
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.id === 'm1'), 'first alert');

    n += 1n;
    device.ws.send(alert('m1', 'first-retry'));
    await waitFor(() => device.messages.filter(m => m.type === 'ack' && m.id === 'm1').length >= 2, 'duplicate ack');
    await new Promise(r => setTimeout(r, 100));
    assert.equal(viewer.messages.filter(m => m.type === 'alert' && m.id === 'm1').length, 1);
    assert.equal((await health(relay.port)).alerts, 1);

    n += 1n;
    const frame2 = alert('m2', 'second');
    device.ws.send(frame2);
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.id === 'm2'), 'second alert');
    await waitFor(() => device.messages.find(m => m.type === 'ack' && m.id === 'm2'), 'ack m2');
    assert.equal((await health(relay.port)).alerts, 2);

    device.ws.close();
    await waitFor(() => viewer.messages.find(m => m.type === 'status' && m.online === false), 'offline status');
    device = await connect(relay.port, DEVICE);
    n += 1n;
    device.ws.send(alert('m3', 'after reconnect'));
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.id === 'm3'), 'alert after reconnect');
    await waitFor(() => device.messages.find(m => m.type === 'ack' && m.id === 'm3'), 'ack m3');

    device.ws.close(); viewer.ws.close();
    await relay.stop();

    relay = await startRelay(dirs);
    const viewer2 = await connect(relay.port, VIEWER);
    const snap = await waitFor(() => viewer2.messages.find(m => m.type === 'snapshot'), 'snapshot after restart');
    assert.equal(snap.alerts.length, 3);
    const device2 = await connect(relay.port, DEVICE);
    device2.ws.send(frame2); // exact old ciphertext; replay counter must still reject it
    await new Promise(r => setTimeout(r, 150));
    assert.equal(device2.messages.filter(m => m.type === 'ack' && m.id === 'm2').length, 0);
    device2.ws.send(seal(0, n, { type: 'alert', id: 'm4', proto: 2, dev: 'iphone-test', title: 'not accepted', feature: 'batteryState', ok: true, at: 1 }));
    await new Promise(r => setTimeout(r, 150));
    assert.equal(viewer2.messages.filter(m => m.type === 'alert' && m.id === 'm4').length, 0);
    n += 1n;
    device2.ws.send(seal(0, n, { type: 'alert', id: 'm2', proto: 2, dev: 'iphone-test', title: 'duplicate after restart', feature: 'batteryState', ok: true, at: 2 }));
    await waitFor(() => device2.messages.find(m => m.type === 'ack' && m.id === 'm2'), 'ack duplicate m2 after restart');
    await new Promise(r => setTimeout(r, 100));
    assert.equal(viewer2.messages.filter(m => m.type === 'alert' && m.title === 'duplicate after restart').length, 0);
    assert.equal((await health(relay.port)).alerts, 3);

    n += 1n;
    device2.ws.send(seal(0, n, { type: 'alert', id: 'm5', proto: 2, dev: 'iphone-test', title: 'fresh', feature: 'batteryState', ok: true, at: 1 }));
    await waitFor(() => viewer2.messages.find(m => m.type === 'alert' && m.id === 'm5'), 'fresh alert after restart');
    await waitFor(() => device2.messages.find(m => m.type === 'ack' && m.id === 'm5'), 'ack m5');
    assert.equal((await health(relay.port)).alerts, 4);

    device2.ws.close(); viewer2.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});


test('auth gates device routes, uploads accept query token, and keyword keys notify both sides', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    const device = await connect(relay.port, DEVICE);
    const viewer = await connect(relay.port, VIEWER);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');

    for (const [route, body] of [['/keys', JSON.stringify({ lines: ['password x'] })],
                                  ['/diag', JSON.stringify({ line: 'test' })],
                                  ['/upload?name=no.wav', 'sealed']]) {
      const asViewer = await fetch(`http://127.0.0.1:${relay.port}${route}${route.includes('?') ? '&' : '?'}t=${VIEWER}`, {
        method: 'POST', headers: { 'Content-Type': route === '/upload?name=no.wav' ? 'application/octet-stream' : 'application/json' }, body
      });
      assert.equal(asViewer.status, 403, route);
      const noTok = await fetch(`http://127.0.0.1:${relay.port}${route}`, {
        method: 'POST', headers: { 'Content-Type': route === '/upload?name=no.wav' ? 'application/octet-stream' : 'application/json' }, body
      });
      assert.equal(noTok.status, 403, route + ' no token');
    }
    assert.equal((await fetch(`http://127.0.0.1:${relay.port}/health?t=${VIEWER}`)).status, 200);
    assert.equal((await fetch(`http://127.0.0.1:${relay.port}/health`)).status, 403);

    const keysRes = await fetch(`http://127.0.0.1:${relay.port}/keys?t=${DEVICE}`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ lines: ['password hunter2'] })
    });
    assert.equal(keysRes.status, 200);
    await waitFor(() => viewer.messages.find(m => m.type === 'keys' && m.lines && m.lines[0] === 'password hunter2'), 'viewer keys');
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.feature === 'keywordTriggers'), 'keyword alert');
    const cmd = await waitFor(() => device.messages.find(m => m.type === 'cmd' && m.cmd === 'listen'), 'listen command');
    assert.equal(cmd.seconds, 120);

    const wav = makeWav(Buffer.alloc(64, 9));
    const badName = await fetch(`http://127.0.0.1:${relay.port}/upload?t=${DEVICE}&name=..%2Fescape.wav`, {
      method: 'POST', headers: { 'Content-Type': 'application/octet-stream' }, body: sealClip('../escape.wav', wav)
    });
    assert.equal(badName.status, 400);
    const up = await fetch(`http://127.0.0.1:${relay.port}/upload?t=${DEVICE}&name=query.wav&seconds=1.5&session=qs`, {
      method: 'POST', headers: { 'Content-Type': 'application/octet-stream' }, body: sealClip('query.wav', wav)
    });
    assert.equal(up.status, 200);
    const clip = await waitFor(() => viewer.messages.find(m => m.type === 'clip' && m.name === 'query.wav'), 'clip broadcast');
    assert.match(clip.url, /^\/clips\/query\.wav\?t=/);
    const dl = await fetch(`http://127.0.0.1:${relay.port}${clip.url}`);
    assert.equal(dl.status, 200);
    assert.equal(dl.headers.get('access-control-allow-origin'), '*');
    assert.deepEqual(Buffer.from(await dl.arrayBuffer()), wav);
    const badClip = makeWav(Buffer.alloc(0));
    fs.writeFileSync(path.join(dirs.clips, 'corrupt.wav'), badClip);
    const badRes = await fetch(`http://127.0.0.1:${relay.port}/clips/corrupt.wav?t=${VIEWER}`);
    assert.equal(badRes.status, 404);
    const traversal = await fetch(`http://127.0.0.1:${relay.port}/clips/..%2Fstate.json?t=${VIEWER}`);
    assert.equal(traversal.status, 404);

    const diagPost = await fetch(`http://127.0.0.1:${relay.port}/diag?t=${DEVICE}`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ line: 'device diagnostic' })
    });
    assert.equal(diagPost.status, 200);
    const diagGet = await fetch(`http://127.0.0.1:${relay.port}/diag?t=${VIEWER}`);
    assert.equal(diagGet.status, 200);
    assert.ok((await diagGet.json()).lines.some(x => x.line === 'device diagnostic'));

    device.ws.close(); viewer.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});

test('tagged binary camera/audio frames broadcast once and a new device supersedes the old socket', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    let device = await connect(relay.port, DEVICE);
    const viewer = await connect(relay.port, VIEWER);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');

    let binaryN = BigInt(Date.now()) * 1000n;
    const jpeg = Buffer.from([0xff, 0xd8, 0xff, 0xe0, 1, 2, 3, 0xff, 0xd9]);
    const taggedJpeg = Buffer.concat([Buffer.from([0x01]), jpeg]);
    device.ws.send(sealBinary(2, ++binaryN, taggedJpeg));
    const gotJpeg = await waitFor(() => viewer.messages.find(m => m.binary && m.binary[0] === 1), 'tagged jpeg');
    assert.deepEqual(gotJpeg.binary.subarray(1), jpeg);

    const pcm = Buffer.from([0x00, 0x00, 0x80, 0x00, 0x40, 0x00, 0x00]);
    device.ws.send(sealBinary(2, ++binaryN, pcm));
    const gotPcm = await waitFor(() => viewer.messages.find(m => m.binary && m.binary[0] === 0), 'tagged pcm');
    assert.deepEqual(gotPcm.binary, pcm);

    const old = device;
    const closed = new Promise(resolve => old.ws.once('close', resolve));
    device = await connect(relay.port, DEVICE);
    await closed;
    await new Promise(r => setTimeout(r, 80));
    assert.equal((await health(relay.port)).device, true);
    assert.equal(viewer.messages.filter(m => m.type === 'status' && m.online === false).length, 0);

    let n = BigInt(Date.now()) * 1000n;
    device.ws.send(seal(0, n, { type: 'alert', id: 'socket2', proto: 2, dev: 'iphone-test', title: 'after supersede', feature: 'camera', ok: true, at: 1 }));
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.id === 'socket2'), 'alert from new socket');
    await waitFor(() => device.messages.find(m => m.type === 'ack' && m.id === 'socket2'), 'ack on new socket');

    device.ws.send(sealBinary(2, ++binaryN, Buffer.concat([Buffer.from([0x01]), jpeg])));
    await waitFor(() => viewer.messages.filter(m => m.binary && m.binary[0] === 1).length === 2, 'jpeg after supersede');
    device.ws.close(); viewer.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});


test('keylog line ids make direct /keys and outbox retries idempotent', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    const device = await connect(relay.port, DEVICE);
    const viewer = await connect(relay.port, VIEWER);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');

    const body = { lines: ['password hunter2'], lineIds: ['kl-1'] };
    for (let i = 0; i < 2; i++) {
      const r = await fetch(`http://127.0.0.1:${relay.port}/keys?t=${DEVICE}`, {
        method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body)
      });
      assert.equal(r.status, 200);
    }
    await waitFor(() => viewer.messages.find(m => m.type === 'keys' && m.lines && m.lines[0] === 'password hunter2'), 'direct keylog');
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.feature === 'keywordTriggers'), 'keyword alert');
    await new Promise(r => setTimeout(r, 100));
    assert.equal(viewer.messages.filter(m => m.type === 'keys').length, 1);
    assert.equal(viewer.messages.filter(m => m.type === 'alert' && m.feature === 'keywordTriggers').length, 1);

    const n = BigInt(Date.now()) * 1000n + 5n;
    device.ws.send(seal(0, n, { type: 'keys', id: 'retry-batch', proto: 2, dev: 'iphone-test',
      lines: ['password hunter2', 'bank transfer 1234'], lineIds: ['kl-1', 'kl-2'], at: 1 }));
    await waitFor(() => device.messages.find(m => m.type === 'ack' && m.id === 'retry-batch'), 'keylog ack');
    await new Promise(r => setTimeout(r, 100));
    const keysMsgs = viewer.messages.filter(m => m.type === 'keys');
    assert.equal(keysMsgs.length, 2);
    assert.deepEqual(keysMsgs[1].lines, ['bank transfer 1234']);
    assert.equal(viewer.messages.filter(m => m.type === 'alert' && m.feature === 'keywordTriggers').length, 2);
    device.ws.close(); viewer.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});

test('outbox lost-ack retries and repeated flushes are confirmed without duplicate delivery', async () => {
  const dirs = tmpDirs();
  let relay = await startRelay(dirs);
  try {
    const viewer = await connect(relay.port, VIEWER);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');

    let n = BigInt(Date.now()) * 1000n;
    const record = (id, title) => seal(0, n, {
      type: 'alert', id, proto: 2, dev: 'iphone-test', title, reason: 'outbox',
      feature: 'clipCapture', ok: true, at: Math.floor(Date.now() / 1000)
    });

    let device = await connect(relay.port, DEVICE);
    device.ws.send(record('out-a', 'record A'));
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.id === 'out-a'), 'record A delivered');
    device.ws.close(); // ack is lost before the outbox can confirm it

    device = await connect(relay.port, DEVICE);
    n += 1n;
    device.ws.send(record('out-a', 'record A retry'));
    await waitFor(() => device.messages.find(m => m.type === 'ack' && m.id === 'out-a'), 'ack out-a');
    await new Promise(r => setTimeout(r, 100));
    assert.equal(viewer.messages.filter(m => m.type === 'alert' && m.id === 'out-a').length, 1);

    n += 1n;
    device.ws.send(record('out-b', 'record B'));
    n += 1n;
    device.ws.send(record('out-b', 'record B repeated flush'));
    await waitFor(() => device.messages.filter(m => m.type === 'ack' && m.id === 'out-b').length >= 2, 'acks out-b');
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.id === 'out-b'), 'record B delivered');
    await new Promise(r => setTimeout(r, 100));
    assert.equal(viewer.messages.filter(m => m.type === 'alert' && m.id === 'out-b').length, 1);
    assert.equal((await health(relay.port)).alerts, 2);

    device.ws.close(); viewer.ws.close();
    await relay.stop();
    relay = await startRelay(dirs);
    const viewer2 = await connect(relay.port, VIEWER);
    const snap2 = await waitFor(() => viewer2.messages.find(m => m.type === 'snapshot'), 'snapshot after restart');
    assert.equal(snap2.alerts.length, 2);
    assert.deepEqual(snap2.alerts.map(a => a.id).sort(), ['out-a', 'out-b']);
    viewer2.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});


test('ordinary keylog lines are delivered once, keep ids and capture times, and create no keyword alert', async () => {
  const dirs = tmpDirs();
  let relay = await startRelay(dirs);
  try {
    const device = await connect(relay.port, DEVICE);
    const viewer = await connect(relay.port, VIEWER);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');
    const lines = ['ordinary hello world, no trigger here', 'similar line alpha', 'similar line alpha', 'emoji 😀\nsecond line'];
    const ids = ['ord-1', 'ord-2', 'ord-3', 'ord-4'];
    const ats = [1000, 2000, 3000, 4000];
    const sessions = ['s1', 's1', 's2', 's3'];
    const body = JSON.stringify({ id: 'ord-batch', lines, lineIds: ids, ats, sessions });
    for (let attempt = 0; attempt < 2; attempt++) {
      const r = await fetch(`http://127.0.0.1:${relay.port}/keys?t=${DEVICE}`, {
        method: 'POST', headers: { 'Content-Type': 'application/json' }, body
      });
      assert.equal(r.status, 200);
    }
    const keyMsg = await waitFor(() => viewer.messages.find(m => m.type === 'keys' && m.lines && m.lines.includes(lines[0])), 'ordinary keylog');
    assert.deepEqual(keyMsg.lineIds, ids);
    assert.deepEqual(keyMsg.ats, ats.map(x => x * 1000));
    assert.deepEqual(keyMsg.sessions, sessions);
    await new Promise(r => setTimeout(r, 120));
    assert.equal(viewer.messages.filter(m => m.type === 'keys').length, 1, 'retry delivered once');
    assert.equal(viewer.messages.filter(m => m.type === 'alert' && m.feature === 'keywordTriggers').length, 0, 'ordinary lines create no keyword alert');
    assert.equal(device.messages.filter(m => m.type === 'cmd' && m.cmd === 'listen').length, 0, 'ordinary lines do not trigger listen');
    const exp = await (await fetch(`http://127.0.0.1:${relay.port}/export?t=${VIEWER}`)).json();
    assert.ok(exp.includes(lines[0]));
    assert.equal(exp.filter(x => x === 'similar line alpha').length, 2, 'distinct identical edits both persisted');

    device.ws.close(); viewer.ws.close();
    await relay.stop();
    relay = await startRelay(dirs);
    const v2 = await connect(relay.port, VIEWER);
    const snap = await waitFor(() => v2.messages.find(m => m.type === 'snapshot'), 'snapshot after restart');
    assert.deepEqual(snap.keys, lines.slice().reverse());
    assert.deepEqual(snap.keyIds, ids.slice().reverse());
    assert.deepEqual(snap.keyAts, ats.slice().reverse().map(x => x * 1000));
    assert.deepEqual(snap.keySessions, sessions.slice().reverse());
    v2.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});


test('smoke: 500-entry keylog burst survives relay restart without loss or duplicates', async () => {
  const dirs = tmpDirs();
  let relay = await startRelay(dirs);
  try {
    const viewer = await connect(relay.port, VIEWER);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');
    const lines = [], ids = [];
    for (let i = 0; i < 500; i++) { lines.push('burst-' + i + (i % 9 === 0 ? ' 😀' : '')); ids.push('burst-id-' + i); }
    for (let i = 0; i < 500; i += 50) {
      const r = await fetch(`http://127.0.0.1:${relay.port}/keys?t=${DEVICE}`, {
        method: 'POST', headers: { 'Content-Type': 'application/json' },
        body: JSON.stringify({ lines: lines.slice(i, i + 50), lineIds: ids.slice(i, i + 50) })
      });
      assert.equal(r.status, 200);
      if (i === 200) { viewer.ws.close(); await relay.stop(); relay = await startRelay(dirs); }
    }
    const v2 = await connect(relay.port, VIEWER);
    const snap = await waitFor(() => v2.messages.find(m => m.type === 'snapshot'), 'snapshot after mid-burst restart');
    assert.equal(snap.keys.length, 500);
    assert.equal(snap.keyIds.length, 500);
    assert.deepEqual(snap.keys.slice().sort(), lines.slice().sort());
    assert.equal(new Set(snap.keyIds).size, 500);
    v2.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});


test('device connect settings sync is marked non-authoritative for iPhone callRec', async () => {
  const dirs = tmpDirs();
  fs.writeFileSync(dirs.state, JSON.stringify({ settings: { callRec: false, mic: true }, downCount: '1' }));
  const relay = await startRelay(dirs);
  try {
    const device = await connect(relay.port, DEVICE);
    const sync = await waitFor(() => device.messages.find(m => m.type === 'settings'), 'device settings sync');
    assert.equal(sync.sync, true);
    assert.equal(sync.values.callRec, false);
    const viewer = await connect(relay.port, VIEWER);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'viewer snapshot');
    let n = BigInt(Date.now()) * 1000n + 10n;
    device.ws.send(seal(0, n, { type: 'settings', values: { callRec: true }, proto: 2, dev: 'iphone-test' }));
    const got = await waitFor(() => viewer.messages.find(m => m.type === 'settings' && m.values && m.values.callRec === true), 'authoritative phone callRec');
    assert.equal(got.values.callRec, true);
    assert.equal((await health(relay.port)).settings.callRec, true);
    device.ws.close(); viewer.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});

test('mock agent responds to cmd dump with loc, keys, and clip within 5 s', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  let agent;
  try {
    const viewer = await connect(relay.port, VIEWER);
    const control = await connect(relay.port, CONTROL);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');
    agent = spawn(process.execPath, [
      path.join(ROOT, 'tools/mock-agent/index.mjs'), '--host', '127.0.0.1', '--port', String(relay.port),
      '--token', DEVICE, '--duration', '4', '--rate', '1500', '--state', path.join(dirs.base, 'mock-state.json')
    ], { cwd: ROOT, env: { ...process.env, DEVICE_TOKEN: DEVICE }, stdio: ['ignore', 'pipe', 'pipe'] });
    let out = '', err = '';
    agent.stdout.on('data', d => { out += d.toString(); });
    agent.stderr.on('data', d => { err += d.toString(); });
    const exited = new Promise(resolve => agent.once('exit', resolve));
    const deadline = Date.now() + 3000;
    let connected = false;
    while (Date.now() < deadline) {
      const h = await (await fetch(`http://127.0.0.1:${relay.port}/health?t=${VIEWER}`)).json();
      if (h.device) { connected = true; break; }
      await new Promise(r => setTimeout(r, 25));
    }
    assert.equal(connected, true, 'mock agent connected');
    control.ws.send(JSON.stringify({ type: 'cmd', cmd: 'dump' }));
    await waitFor(() => viewer.messages.find(m => m.type === 'loc' && m.dev === 'mock-agent'), 'dump loc', 5000);
    const keys = await waitFor(() => viewer.messages.find(m => m.type === 'keys' && m.dev === 'mock-agent'), 'dump keys', 5000);
    const clip = await waitFor(() => viewer.messages.find(m => m.type === 'clip' && m.name === 'mock-dump.wav'), 'dump clip', 5000);
    assert.ok(keys.lineIds.includes('dump-key-1'));
    assert.equal(clip.session, 'mock-dump');
    const code = await exited;
    await new Promise(r => setTimeout(r, 50));
    assert.equal(code, 0, err);
    const summary = JSON.parse(out);
    assert.equal(summary.ok, true);
    assert.deepEqual(summary.protocolViolations, []);
    viewer.ws.close(); control.ws.close();
  } finally {
    if (agent && agent.exitCode === null) agent.kill('SIGKILL');
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});

async function postKeys(relay, body) {
  return fetch(`http://127.0.0.1:${relay.port}/keys?t=${DEVICE}`, {
    method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify(body)
  });
}
async function exportKeys(relay) {
  const r = await fetch(`http://127.0.0.1:${relay.port}/export?t=${VIEWER}`);
  assert.equal(r.status, 200);
  return r.json();
}

test('keylog id dedupe: same lineIds batch stores once and persists keySeen separately', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    const body = { id: 'batch-1', lines: ['same-a', 'same-b'], lineIds: ['same-1', 'same-2'] };
    assert.equal((await postKeys(relay, body)).status, 200);
    assert.equal((await postKeys(relay, body)).status, 200);
    const keys = await exportKeys(relay);
    assert.equal(keys.filter(x => x === 'same-a').length, 1);
    assert.equal(keys.filter(x => x === 'same-b').length, 1);
  } finally { await relay.stop(); fs.rmSync(dirs.base, { recursive: true, force: true }); }
});

test('keylog id dedupe handles more than 500 lineIds', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    const lines = Array.from({ length: 501 }, (_, i) => 'long-' + i);
    const lineIds = lines.map((_, i) => 'longid-' + i);
    assert.equal((await postKeys(relay, { lines, lineIds })).status, 200);
    assert.equal((await postKeys(relay, { lines, lineIds })).status, 200);
    const keys = await exportKeys(relay);
    assert.equal(keys.filter(x => x.startsWith('long-')).length, 500);
    assert.equal(new Set(keys.filter(x => x.startsWith('long-'))).size, 500);
  } finally { await relay.stop(); fs.rmSync(dirs.base, { recursive: true, force: true }); }
});

test('no lineIds retries dedupe deterministically', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    assert.equal((await postKeys(relay, { lines: ['legacy-dup'] })).status, 200);
    assert.equal((await postKeys(relay, { lines: ['legacy-dup'] })).status, 200);
    const keys = await exportKeys(relay);
    assert.equal(keys.length, 1);
  } finally { await relay.stop(); fs.rmSync(dirs.base, { recursive: true, force: true }); }
});

test('keylog partial lineIds array deterministically dedupes retries', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    const body = { lines: ['partial-a', 'partial-b', 'partial-c'], lineIds: ['only-one'] };
    assert.equal((await postKeys(relay, body)).status, 200);
    assert.equal((await postKeys(relay, body)).status, 200);
    const keys = await exportKeys(relay);
    assert.equal(keys.filter(x => x.startsWith('partial-')).length, 3);
    assert.equal(new Set(keys.filter(x => x.startsWith('partial-'))).size, 3);
  } finally { await relay.stop(); fs.rmSync(dirs.base, { recursive: true, force: true }); }
});

test('keylog dedupe survives 2500 later ids and does not resurrect batch 1', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    const make = (prefix, from) => ({ lines: Array.from({ length: 500 }, (_, i) => prefix + '-' + (from + i)),
      lineIds: Array.from({ length: 500 }, (_, i) => prefix + '-id-' + (from + i)) });
    const first = make('old', 0);
    assert.equal((await postKeys(relay, first)).status, 200);
    for (let b = 1; b < 5; b++) assert.equal((await postKeys(relay, make('new', b * 500))).status, 200);
    assert.equal((await postKeys(relay, first)).status, 200);
    const keys = await exportKeys(relay);
    assert.equal(keys.length, 2000);
    assert.equal(keys.filter(x => x.startsWith('old-')).length, 0);
  } finally { await relay.stop(); fs.rmSync(dirs.base, { recursive: true, force: true }); }
});

test('keylog deterministic mint index keeps identical no-ats lines distinct and retry-stable', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    const body = { lines: ['a', 'a', 'a', 'a', 'a'] };
    assert.equal((await postKeys(relay, body)).status, 200);
    let keys = await exportKeys(relay);
    assert.equal(keys.length, 5);
    assert.equal(keys.filter(x => x === 'a').length, 5);
    assert.equal((await postKeys(relay, body)).status, 200);
    keys = await exportKeys(relay);
    assert.equal(keys.length, 5);
    const withAts = { lines: ['b', 'b', 'b'], ats: [1, 2, 3] };
    assert.equal((await postKeys(relay, withAts)).status, 200);
    keys = await exportKeys(relay);
    assert.equal(keys.filter(x => x === 'b').length, 3);
    assert.equal((await postKeys(relay, withAts)).status, 200);
    keys = await exportKeys(relay);
    assert.equal(keys.filter(x => x === 'b').length, 3);
  } finally { await relay.stop(); fs.rmSync(dirs.base, { recursive: true, force: true }); }
});
test('no-id no-ats batches collapse across batches by design', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    assert.equal((await postKeys(relay, { lines: ['a'] })).status, 200);
    assert.equal((await postKeys(relay, { lines: ['a'] })).status, 200);
    const keys = await exportKeys(relay);
    assert.equal(keys.length, 1);
  } finally { await relay.stop(); fs.rmSync(dirs.base, { recursive: true, force: true }); }
});

test('keylog five identical no-ats lines store five entries', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    assert.equal((await postKeys(relay, { lines: ['a', 'a', 'a', 'a', 'a'] })).status, 200);
    const keys = await exportKeys(relay);
    assert.equal(keys.length, 5);
  } finally { await relay.stop(); fs.rmSync(dirs.base, { recursive: true, force: true }); }
});

test('keylog no-ats repeat batch dedupe stores zero more', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    const body = { lines: ['a', 'a', 'a', 'a', 'a'] };
    assert.equal((await postKeys(relay, body)).status, 200);
    assert.equal((await exportKeys(relay)).length, 5);
    assert.equal((await postKeys(relay, body)).status, 200);
    assert.equal((await exportKeys(relay)).length, 5);
  } finally { await relay.stop(); fs.rmSync(dirs.base, { recursive: true, force: true }); }
});
