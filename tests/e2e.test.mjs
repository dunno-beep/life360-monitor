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

const DEVICE = 'e2edevice' + crypto.randomBytes(12).toString('hex');
const VIEWER = 'e2eviewer' + crypto.randomBytes(12).toString('hex');
const CONTROL = 'e2econtrol' + crypto.randomBytes(12).toString('hex');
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
  head[0] = dir; head.writeBigUInt64BE(BigInt(n), 1);
  return Buffer.concat([head, iv, ct, c.getAuthTag()]).toString('base64');
}
function open(b64) {
  const b = Buffer.from(b64, 'base64');
  const dir = b[0], n = b.readBigUInt64BE(1), iv = b.subarray(9, 21), tag = b.subarray(b.length - 16), ct = b.subarray(21, b.length - 16);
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
    s.listen(0, '127.0.0.1', () => { const port = s.address().port; s.close(() => resolve(port)); });
  });
}
async function startRelay(dirs) {
  const port = await freePort();
  const proc = spawn(process.execPath, ['server.js'], {
    cwd: SERVER_DIR,
    env: {
      ...process.env, HOST: '127.0.0.1', PORT: String(port),
      DEVICE_TOKEN: DEVICE, VIEWER_TOKEN: VIEWER, CONTROL_TOKEN: CONTROL,
      CLIP_DIR: dirs.clips, STATE_FILE: dirs.state, NTFY: '', MQTT_DISABLED: '1'
    },
    stdio: ['ignore', 'pipe', 'pipe']
  });
  let stderr = '';
  proc.stderr.on('data', d => { stderr += d.toString(); });
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('relay start timeout: ' + stderr)), 8000);
    const onData = d => { if (d.toString().includes('relay on')) { clearTimeout(timer); proc.stdout.off('data', onData); resolve(); } };
    proc.stdout.on('data', onData);
    proc.once('exit', code => { clearTimeout(timer); reject(new Error('relay exited ' + code + ': ' + stderr)); });
  });
  return {
    port, proc,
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
async function waitFor(fn, label, timeout = 5000) {
  const end = Date.now() + timeout;
  while (Date.now() < end) {
    const v = fn();
    if (v) return v;
    await new Promise(r => setTimeout(r, 20));
  }
  throw new Error('timeout waiting for ' + label);
}
function tmpDirs() {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'l360-e2e-'));
  return { base, clips: path.join(base, 'clips'), state: path.join(base, 'state.json') };
}

test('encrypted iPhone/viewer simulation persists keys, photo, history, clips, commands, and dedupe across restart', async () => {
  const dirs = tmpDirs();
  let relay = await startRelay(dirs);
  try {
    let device = await connect(relay.port, DEVICE);
    const viewer = await connect(relay.port, VIEWER);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');

    let n = BigInt(Date.now()) * 1000n + 100n;
    async function sendFromPhone(obj) {
      n += 1n;
      const id = obj.id || 'evt-' + n;
      const frame = seal(0, n, { ...obj, id, proto: 2, dev: 'iphone-test', at: 1700000000 });
      device.ws.send(frame);
      await waitFor(() => device.messages.find(m => m.type === 'ack' && m.id === id), 'ack ' + id);
      return { id, frame };
    }

    const jpeg = makeJpeg();
    await sendFromPhone({ type: 'photo', b64: jpeg.toString('base64') });
    const seenPhoto = await waitFor(() => viewer.messages.find(m => m.type === 'photo'), 'photo broadcast');
    assert.deepEqual(Buffer.from(seenPhoto.b64, 'base64'), jpeg);

    await sendFromPhone({ type: 'photo', b64: Buffer.from([0xff, 0xd8, 0xff]).toString('base64') });
    await waitFor(() => viewer.messages.find(m => m.type === 'media-error'), 'rejected photo error');

    await sendFromPhone({ type: 'keys', lines: ['password hunter2', 'bank code 1234'] });
    await waitFor(() => viewer.messages.find(m => m.type === 'keys' && m.lines.includes('password hunter2')), 'key event');

    await sendFromPhone({ type: 'hist', rows: [{ type: 'loc', t: 111, lat: 1.25, lng: 3.5 }, { type: 'motion', t: 112 }] });
    await waitFor(() => viewer.messages.find(m => m.type === 'hist' && m.rows.length === 2), 'history event');

    await sendFromPhone({ type: 'gps', lat: 12.25, lng: -7.5 });
    await waitFor(() => viewer.messages.find(m => m.type === 'gps' && m.lat === 12.25), 'gps event');

    const wav1 = makeWav(Buffer.alloc(320, 11));
    const up1 = await fetch(`http://127.0.0.1:${relay.port}/upload?name=sim.wav&seconds=2&session=sim-s`, {
      method: 'POST', headers: { Authorization: 'Bearer ' + DEVICE, 'Content-Type': 'application/octet-stream' }, body: sealClip('sim.wav', wav1)
    });
    assert.equal(up1.status, 200);
    const clipMsg = await waitFor(() => viewer.messages.find(m => m.type === 'clip' && m.name === 'sim.wav'), 'clip broadcast');
    assert.equal(clipMsg.session, 'sim-s');

    const wav2 = makeWav(Buffer.alloc(960, 19));
    const upDup = await fetch(`http://127.0.0.1:${relay.port}/upload?name=sim.wav&seconds=6&session=sim-s2`, {
      method: 'POST', headers: { Authorization: 'Bearer ' + DEVICE, 'Content-Type': 'application/octet-stream' }, body: sealClip('sim.wav', wav2)
    });
    assert.equal(upDup.status, 200);

    const badClips = [
      ['empty.wav', makeWav(Buffer.alloc(0))],
      ['header.wav', (() => { const b = makeWav(Buffer.alloc(0)); b.writeUInt32LE(640, 40); return b; })()],
      ['trunc.wav', makeWav(Buffer.alloc(640, 1)).subarray(0, 300)],
      ['tiny.wav', Buffer.from('RIFF')]
    ];
    for (const [name, body] of badClips) {
      const r = await fetch(`http://127.0.0.1:${relay.port}/upload?name=${name}`, {
        method: 'POST', headers: { Authorization: 'Bearer ' + DEVICE, 'Content-Type': 'application/octet-stream' }, body: sealClip(name, body)
      });
      assert.equal(r.status, 400, name + ' rejected');
    }

    const control = await connect(relay.port, CONTROL);
    control.ws.send(JSON.stringify({ type: 'settings', values: { mic: true }, micMode: 'always', keywords: ['secretword'] }));
    await waitFor(() => viewer.messages.find(m => m.type === 'settings' && m.micMode === 'always'), 'settings broadcast');

    const cmdCount = device.messages.filter(m => m.type === 'cmd').length;
    control.ws.send(JSON.stringify({ type: 'cmd', cmd: 'micOn' }));
    await waitFor(() => device.messages.find(m => m.type === 'cmd' && m.cmd === 'micOn'), 'mic command');
    control.ws.send(JSON.stringify({ type: 'cmd', cmd: 'snap' }));
    await waitFor(() => device.messages.find(m => m.type === 'cmd' && m.cmd === 'snap'), 'camera command');

    viewer.ws.send(JSON.stringify({ type: 'cmd', cmd: 'snap' }));
    await new Promise(r => setTimeout(r, 120));
    assert.equal(device.messages.filter(m => m.type === 'cmd').length, cmdCount + 2, 'viewer cannot send commands');

    await sendFromPhone({ type: 'keys', lines: ['contains secretword here'] });
    await waitFor(() => device.messages.find(m => m.type === 'cmd' && m.cmd === 'listen'), 'keyword command');

    const dupFrame = seal(0, ++n, { type: 'alert', id: 'dup-id', proto: 2, dev: 'iphone-test', title: 'once', feature: 'camera', ok: true, at: 1 });
    device.ws.send(dupFrame);
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.id === 'dup-id'), 'dup first');
    const dupFrame2 = seal(0, ++n, { type: 'alert', id: 'dup-id', proto: 2, dev: 'iphone-test', title: 'twice', feature: 'camera', ok: true, at: 2 });
    device.ws.send(dupFrame2);
    await waitFor(() => device.messages.filter(m => m.type === 'ack' && m.id === 'dup-id').length >= 2, 'dup second ack');
    assert.equal(viewer.messages.filter(m => m.type === 'alert' && m.id === 'dup-id').length, 1);

    const oldFrame = seal(0, ++n, { type: 'alert', id: 'before-offline', proto: 2, dev: 'iphone-test', title: 'offline', feature: 'camera', ok: true, at: 3 });
    device.ws.send(oldFrame);
    await waitFor(() => device.messages.find(m => m.type === 'ack' && m.id === 'before-offline'), 'pre-offline ack');
    device.ws.close();
    await waitFor(() => viewer.messages.find(m => m.type === 'status' && m.online === false), 'offline status');
    device = await connect(relay.port, DEVICE);
    device.ws.send(oldFrame);
    await new Promise(r => setTimeout(r, 120));
    assert.equal(device.messages.filter(m => m.type === 'ack' && m.id === 'before-offline').length, 0, 'stale ciphertext not acked');
    await sendFromPhone({ type: 'alert', id: 'after-offline', title: 'reconnected', feature: 'camera', ok: true });
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.id === 'after-offline'), 'post-reconnect alert');

    device.ws.close(); viewer.ws.close(); control.ws.close();
    await relay.stop();

    relay = await startRelay(dirs);
    const v2 = await connect(relay.port, VIEWER);
    const snap = await waitFor(() => v2.messages.find(m => m.type === 'snapshot'), 'snapshot after full restart');
    assert.deepEqual(Buffer.from(snap.photo, 'base64'), jpeg);
    assert.equal(snap.gps.lat, 12.25);
    assert.ok(snap.keys.includes('password hunter2'));
    assert.ok(snap.hist.some(r => r.type === 'loc' && r.lat === 1.25));
    assert.ok(snap.alerts.some(a => a.id === 'dup-id'));
    assert.equal(snap.clips.length, 1);
    assert.equal(snap.clips[0].name, 'sim.wav');
    assert.equal(snap.clips[0].session, 'sim-s2');
    assert.equal(snap.settings.micMode, 'always');
    const clip = await fetch(`http://127.0.0.1:${relay.port}${snap.clips[0].url}`);
    assert.equal(clip.status, 200);
    assert.deepEqual(Buffer.from(await clip.arrayBuffer()), wav2);

    const d2 = await connect(relay.port, DEVICE);
    const dupReload = seal(0, ++n, { type: 'alert', id: 'dup-id', proto: 2, dev: 'iphone-test', title: 'after restart dup', feature: 'camera', ok: true, at: 4 });
    d2.ws.send(dupReload);
    await waitFor(() => d2.messages.find(m => m.type === 'ack' && m.id === 'dup-id'), 'ack duplicate after restart');
    await new Promise(r => setTimeout(r, 100));
    assert.equal(v2.messages.filter(m => m.type === 'alert' && m.id === 'dup-id').length, 0);
    assert.equal(snap.alerts.filter(a => a.id === 'dup-id').length, 1);
    const fresh = seal(0, ++n, { type: 'alert', id: 'fresh-after-restart', proto: 2, dev: 'iphone-test', title: 'fresh', feature: 'camera', ok: true, at: 5 });
    d2.ws.send(fresh);
    await waitFor(() => v2.messages.find(m => m.type === 'alert' && m.id === 'fresh-after-restart'), 'fresh alert after restart');
    await waitFor(() => d2.messages.find(m => m.type === 'ack' && m.id === 'fresh-after-restart'), 'fresh ack after restart');
    d2.ws.close(); v2.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});


test('refresh requests relay snapshot and syncNow, flushes queued records once, and keeps streaming', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    const device = await connect(relay.port, DEVICE);
    const viewer = await connect(relay.port, VIEWER);
    const control = await connect(relay.port, CONTROL);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'viewer initial snapshot');
    await waitFor(() => control.messages.find(m => m.type === 'snapshot'), 'control initial snapshot');

    control.ws.send(JSON.stringify({ type: 'snapshotRequest', id: 'refresh-1' }));
    const snap1 = await waitFor(() => control.messages.find(m => m.type === 'snapshot' && m.refreshId === 'refresh-1'), 'refresh snapshot');
    assert.equal(snap1.online, true);

    control.ws.send(JSON.stringify({ type: 'cmd', cmd: 'syncNow', id: 'refresh-1' }));
    const cmd = await waitFor(() => device.messages.find(m => m.type === 'cmd' && m.cmd === 'syncNow' && m.id === 'refresh-1'), 'syncNow command');
    assert.equal(cmd.id, 'refresh-1');

    let n = BigInt(Date.now()) * 1000n + 900n;
    const queuedAlert = seal(0, ++n, { type: 'alert', id: 'queued-r1', proto: 2, dev: 'iphone-test',
      title: 'queued after refresh', reason: 'buffered', feature: 'batteryState', ok: true, at: Math.floor(Date.now() / 1000) });
    const queuedLoc = seal(0, ++n, { type: 'loc', id: 'queued-loc-r1', proto: 2, dev: 'iphone-test',
      lat: 12.5, lng: -7.25, t: Math.floor(Date.now() / 1000), at: Math.floor(Date.now() / 1000) });
    const queuedKeys = seal(0, ++n, { type: 'keys', id: 'queued-keys-r1', proto: 2, dev: 'iphone-test',
      lines: ['refresh 😀 key'], lineIds: ['rk1'], at: Date.now() });
    const queuedHist = seal(0, ++n, { type: 'hist', id: 'queued-hist-r1', proto: 2, dev: 'iphone-test',
      rows: [{ type: 'motion', t: 2 }, { type: 'loc', t: 1, lat: 12.5, lng: -7.25 }] });
    const syncAck = seal(0, ++n, { type: 'sync', id: 'refresh-1:sync', requestId: 'refresh-1', proto: 2,
      dev: 'iphone-test', ok: true, cameraLive: false, micOn: false, session: 's-refresh', queued: 0 });
    device.ws.send(queuedAlert);
    device.ws.send(queuedLoc);
    device.ws.send(queuedKeys);
    device.ws.send(queuedHist);
    device.ws.send(syncAck);

    await waitFor(() => control.messages.find(m => m.type === 'alert' && m.id === 'queued-r1'), 'queued alert');
    await waitFor(() => control.messages.find(m => m.type === 'loc' && m.id === 'queued-loc-r1'), 'queued location');
    await waitFor(() => control.messages.find(m => m.type === 'keys' && m.lineIds && m.lineIds.includes('rk1')), 'queued keys');
    await waitFor(() => control.messages.find(m => m.type === 'hist' && m.rows && m.rows.length === 2), 'queued history');
    const ackSeen = await waitFor(() => control.messages.find(m => m.type === 'sync' && m.requestId === 'refresh-1'), 'sync acknowledgement');
    assert.equal(ackSeen.cameraLive, false);
    assert.equal(ackSeen.micOn, false);
    assert.equal(ackSeen.session, 's-refresh');

    n += 1n;
    device.ws.send(seal(0, n, { type: 'alert', id: 'queued-r1', proto: 2, dev: 'iphone-test',
      title: 'duplicate queued once', reason: 'retry', feature: 'batteryState', ok: true, at: Math.floor(Date.now() / 1000) }));
    await waitFor(() => device.messages.filter(m => m.type === 'ack' && m.id === 'queued-r1').length >= 2, 'duplicate queued ack');
    await new Promise(r => setTimeout(r, 100));
    assert.equal(control.messages.filter(m => m.type === 'alert' && m.id === 'queued-r1').length, 1, 'queued record delivered exactly once');
    assert.equal(viewer.messages.filter(m => m.type === 'alert' && m.id === 'queued-r1').length, 1);

    control.ws.send(JSON.stringify({ type: 'snapshotRequest', id: 'refresh-2' }));
    const snap2 = await waitFor(() => control.messages.find(m => m.type === 'snapshot' && m.refreshId === 'refresh-2'), 'second refresh snapshot');
    assert.equal(snap2.online, true);
    assert.equal(snap2.alerts.filter(a => a.id === 'queued-r1').length, 1);
    assert.equal(snap2.keys.filter(k => k === 'refresh 😀 key').length, 1);
    assert.equal(snap2.hist.filter(r => r.type === 'motion').length, 1);
    assert.equal(snap2.gps.lat, 12.5);
    assert.equal(snap2.keys.includes('refresh 😀 key'), true);

    // A read-only viewer cannot request snapshots or send refresh commands.
    viewer.ws.send(JSON.stringify({ type: 'snapshotRequest', id: 'unauth-snap' }));
    viewer.ws.send(JSON.stringify({ type: 'cmd', cmd: 'syncNow', id: 'unauth-sync' }));
    await new Promise(r => setTimeout(r, 120));
    assert.equal(viewer.messages.filter(m => m.type === 'snapshot' && m.refreshId === 'unauth-snap').length, 0);
    assert.equal(device.messages.filter(m => m.type === 'cmd' && m.id === 'unauth-sync').length, 0);

    // Normal streaming continues after the manual refresh request completes.
    n += 1n;
    const afterId = 'after-refresh';
    device.ws.send(seal(0, n, { type: 'alert', id: afterId, proto: 2, dev: 'iphone-test',
      title: 'stream continues', reason: 'live', feature: 'camera', ok: true, at: Math.floor(Date.now() / 1000) }));
    await waitFor(() => viewer.messages.find(m => m.type === 'alert' && m.id === afterId), 'automatic alert after refresh');
    await waitFor(() => device.messages.find(m => m.type === 'ack' && m.id === afterId), 'automatic ack after refresh');

    // Offline refresh snapshot still carries existing data and reports offline.
    device.ws.close();
    await waitFor(() => control.messages.find(m => m.type === 'status' && m.online === false), 'offline status');
    control.ws.send(JSON.stringify({ type: 'snapshotRequest', id: 'refresh-offline' }));
    const offSnap = await waitFor(() => control.messages.find(m => m.type === 'snapshot' && m.refreshId === 'refresh-offline'), 'offline snapshot');
    assert.equal(offSnap.online, false);
    assert.equal(offSnap.alerts.filter(a => a.id === 'queued-r1').length, 1);
    control.ws.send(JSON.stringify({ type: 'cmd', cmd: 'syncNow', id: 'refresh-offline' }));
    await waitFor(() => control.messages.filter(m => m.type === 'status' && m.online === false).length >= 2, 'offline refresh status');

    viewer.ws.close(); control.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});
