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

const DEVICE = 'kldevice' + crypto.randomBytes(12).toString('hex');
const VIEWER = 'klviewer' + crypto.randomBytes(12).toString('hex');
const CONTROL = 'klcontrol' + crypto.randomBytes(12).toString('hex');
const MASTER = crypto.createHash('sha256').update(DEVICE).digest();

const DASH = fs.readFileSync(path.join(ROOT, 'server/public/index.html'), 'utf8');
const SERVER = fs.readFileSync(path.join(ROOT, 'server/server.js'), 'utf8');
const IOS_RELAY = fs.readFileSync(path.join(ROOT, 'iphone/Relay.swift'), 'utf8');
const IOS_KEYBOARD = fs.readFileSync(path.join(ROOT, 'iphone/Keyboard.swift'), 'utf8');
const IOS_KEYBOARD_CORE = fs.readFileSync(path.join(ROOT, 'iphone/KeyboardCore.swift'), 'utf8');
const IOS_TRANSPORT_CORE = fs.readFileSync(path.join(ROOT, 'iphone/TransportCore.swift'), 'utf8');
const README = fs.readFileSync(path.join(ROOT, 'README.md'), 'utf8');
const LIMITS = fs.readFileSync(path.join(ROOT, 'docs/LIMITS.md'), 'utf8');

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
function tmpDirs() {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'l360-keylog-refresh-'));
  return { base, clips: path.join(base, 'clips'), state: path.join(base, 'state.json') };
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

test('syncNow signals a live keyboard flush without claiming inactive pending entries were flushed', () => {
  const sync = IOS_RELAY.slice(IOS_RELAY.indexOf('case "syncNow":'), IOS_RELAY.indexOf('default: break'));
  assert.match(sync, /KeylogFlushSignal\.post\(\)/);
  assert.match(sync, /Outbox\.shared\.flush\(\)/);
  assert.doesNotMatch(sync, /keylogFlushed\s*[:=]\s*true/i);
  assert.match(IOS_RELAY, /Mqtt\.shared\.onUp = \{[^}]*KeylogFlushSignal\.post\(\)/);
  assert.match(IOS_RELAY, /Sock\.shared\.onUp = \{[^}]*KeylogFlushSignal\.post\(\)/);
  assert.match(IOS_KEYBOARD_CORE, /CFNotificationCenterPostNotification\(CFNotificationCenterGetDarwinNotifyCenter\(\)/);
  assert.match(IOS_KEYBOARD, /CFNotificationCenterAddObserver\(CFNotificationCenterGetDarwinNotifyCenter\(\)/);
  assert.match(IOS_KEYBOARD, /override func viewWillAppear\(/);
  assert.match(IOS_KEYBOARD, /if core\.hasPending \{ flush\(\) \}/);
  assert.doesNotMatch(IOS_TRANSPORT_CORE, /keylogFlushed/i);
  assert.match(README, /no public API to launch or wake an inactive, suspended, or terminated keyboard extension/i);
  assert.match(README, /does not flush keylog data/i);
  assert.match(LIMITS, /no public API.*wake.*inactive keyboard extension/i);
  assert.match(LIMITS, /no App Group|not introduced here|Without a shared App Group/i);
});

test('ordinary pending keylog survives Refresh and reconnect, then arrives once in order on keyboard reactivation', async () => {
  const dirs = tmpDirs();
  const relay = await startRelay(dirs);
  try {
    let device = await connect(relay.port, DEVICE);
    const viewer = await connect(relay.port, VIEWER);
    const control = await connect(relay.port, CONTROL);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'viewer initial snapshot');
    await waitFor(() => control.messages.find(m => m.type === 'snapshot'), 'control initial snapshot');

    // Ordinary non-keyword edits are pending only in the extension's local queue
    // while the extension is inactive (also persisted across its process restart).
    const persisted = {
      lines: ['hello wor', 'hello world', 'hello world again'],
      ids: ['ord-k-1', 'ord-k-2', 'ord-k-3']
    };

    control.ws.send(JSON.stringify({ type: 'snapshotRequest', id: 'refresh-kl-1' }));
    const snap1 = await waitFor(() => control.messages.find(m => m.type === 'snapshot' && m.refreshId === 'refresh-kl-1'), 'refresh snapshot');
    assert.equal(snap1.online, true);
    assert.deepEqual(snap1.keys, []);

    control.ws.send(JSON.stringify({ type: 'cmd', cmd: 'syncNow', id: 'refresh-kl-1' }));
    const cmd = await waitFor(() => device.messages.find(m => m.type === 'cmd' && m.cmd === 'syncNow' && m.id === 'refresh-kl-1'), 'syncNow command');
    assert.equal(cmd.id, 'refresh-kl-1');

    let n = BigInt(Date.now()) * 1000n + 1200n;
    device.ws.send(seal(0, ++n, { type: 'alert', id: 'outbox-kl-1', proto: 2, dev: 'iphone-test',
      title: 'queued outbox alert', reason: 'refresh', feature: 'batteryState', ok: true, at: Math.floor(Date.now() / 1000) }));
    const syncAck = seal(0, ++n, { type: 'sync', id: 'refresh-kl-1:sync', requestId: 'refresh-kl-1', proto: 2,
      dev: 'iphone-test', ok: true, cameraLive: false, micOn: false, session: 's-kl', queued: 0 });
    device.ws.send(syncAck);
    const ack = await waitFor(() => control.messages.find(m => m.type === 'sync' && m.requestId === 'refresh-kl-1'), 'sync ack');
    assert.equal(ack.ok, true);
    assert.equal('keylogFlushed' in ack, false, 'sync ack does not claim keylog was flushed');
    await waitFor(() => control.messages.find(m => m.type === 'alert' && m.id === 'outbox-kl-1'), 'outbox alert');

    // Refresh only refreshed the app outbox and relay snapshot; inactive extension
    // entries are still pending and have not been reported as delivered.
    await new Promise(r => setTimeout(r, 120));
    assert.equal(viewer.messages.filter(m => m.type === 'keys').length, 0, 'refresh alone does not deliver extension pending keylog');
    control.ws.send(JSON.stringify({ type: 'snapshotRequest', id: 'refresh-kl-2' }));
    const snap2 = await waitFor(() => control.messages.find(m => m.type === 'snapshot' && m.refreshId === 'refresh-kl-2'), 'second snapshot');
    assert.deepEqual(snap2.keys, []);

    // Reconnect the device; the extension is still inactive so pending entries remain local.
    const closed = new Promise(resolve => device.ws.once('close', resolve));
    device.ws.close();
    await closed;
    device = await connect(relay.port, DEVICE);
    await new Promise(r => setTimeout(r, 100));
    assert.equal(viewer.messages.filter(m => m.type === 'keys').length, 0, 'reconnect does not fabricate keylog delivery');
    assert.equal(viewer.messages.filter(m => m.type === 'alert' && m.feature === 'keywordTriggers').length, 0);

    // Keyboard reactivation: extension reloads its persisted local queue and flushes it.
    const body = JSON.stringify({ id: 'ord-batch-1', lines: persisted.lines, lineIds: persisted.ids });
    let r = await fetch(`http://127.0.0.1:${relay.port}/keys?t=${DEVICE}`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body
    });
    assert.equal(r.status, 200);
    const keyMsg = await waitFor(() => viewer.messages.find(m => m.type === 'keys' && m.lines && m.lines.includes(persisted.lines[0])), 'reactivation keylog');
    assert.deepEqual(keyMsg.lines, persisted.lines, 'ordinary pending entries arrive in order');
    assert.deepEqual(keyMsg.lineIds, persisted.ids);

    // Retries after keyboard restart/reactivation reuse the same ids and do not duplicate.
    for (let i = 0; i < 2; i++) {
      r = await fetch(`http://127.0.0.1:${relay.port}/keys?t=${DEVICE}`, {
        method: 'POST', headers: { 'Content-Type': 'application/json' }, body
      });
      assert.equal(r.status, 200);
    }
    await new Promise(r => setTimeout(r, 120));
    const keyMsgs = viewer.messages.filter(m => m.type === 'keys');
    assert.equal(keyMsgs.length, 1, 'entries arrive exactly once');
    assert.deepEqual(keyMsgs[0].lines, persisted.lines, 'order is stable without duplicates');
    assert.equal(viewer.messages.filter(m => m.type === 'alert' && m.feature === 'keywordTriggers').length, 0, 'ordinary text creates no keyword alerts');

    control.ws.send(JSON.stringify({ type: 'snapshotRequest', id: 'refresh-kl-3' }));
    const snap3 = await waitFor(() => control.messages.find(m => m.type === 'snapshot' && m.refreshId === 'refresh-kl-3'), 'final snapshot');
    assert.equal(snap3.keys.filter(k => k === persisted.lines[0]).length, 1);
    assert.equal(snap3.keys.filter(k => k === persisted.lines[1]).length, 1);
    assert.equal(snap3.keys.filter(k => k === persisted.lines[2]).length, 1);
    assert.equal(snap3.keyIds.length, snap3.keys.length);
    const id0 = snap3.keyIds.indexOf(persisted.ids[0]);
    const id1 = snap3.keyIds.indexOf(persisted.ids[1]);
    const id2 = snap3.keyIds.indexOf(persisted.ids[2]);
    assert.ok(id0 >= 0 && id1 >= 0 && id2 >= 0, 'snapshot carries persisted entry ids');
    assert.ok(id2 < id1 && id1 < id0, 'snapshot ids stay aligned newest-first');

    device.ws.close(); viewer.ws.close(); control.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});

test('keylog capture timestamps and sessions propagate through relay snapshot and restart', async () => {
  const dirs = tmpDirs();
  let relay = await startRelay(dirs);
  try {
    const viewer = await connect(relay.port, VIEWER);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');
    const body = JSON.stringify({
      id: 'ts-batch', lines: ['older edit', 'newer edit'],
      lineIds: ['ts-old', 'ts-new'],
      ats: [1700000001000, 1700000003000],
      sessions: ['s1', 's2']
    });
    let r = await fetch(`http://127.0.0.1:${relay.port}/keys?t=${DEVICE}`, {
      method: 'POST', headers: { 'Content-Type': 'application/json' }, body
    });
    assert.equal(r.status, 200);
    const live = await waitFor(() => viewer.messages.find(m => m.type === 'keys' && m.lineIds && m.lineIds.includes('ts-old')), 'live timestamped keylog');
    assert.deepEqual(live.ats, [1700000001000, 1700000003000]);
    assert.deepEqual(live.sessions, ['s1', 's2']);
    await new Promise(res => setTimeout(res, 200));
    viewer.ws.close();
    await relay.stop();
    relay = await startRelay(dirs);
    const control = await connect(relay.port, CONTROL);
    await waitFor(() => control.messages.find(m => m.type === 'snapshot'), 'restarted snapshot');
    control.ws.send(JSON.stringify({ type: 'snapshotRequest', id: 'ts-snap' }));
    const snap = await waitFor(() => control.messages.find(m => m.type === 'snapshot' && m.refreshId === 'ts-snap'), 'timestamp snapshot');
    const iOld = snap.keyIds.indexOf('ts-old');
    const iNew = snap.keyIds.indexOf('ts-new');
    assert.ok(iOld >= 0 && iNew >= 0);
    assert.equal(snap.keyAts[iOld], 1700000001000);
    assert.equal(snap.keyAts[iNew], 1700000003000);
    assert.equal(snap.keySessions[iOld], 's1');
    assert.equal(snap.keySessions[iNew], 's2');
    control.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(dirs.base, { recursive: true, force: true });
  }
});
