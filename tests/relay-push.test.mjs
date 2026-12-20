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

const DEVICE = 'relaypush-device-fixed';
const VIEWER = 'relaypush-viewer-fixed';
const CONTROL = 'relaypush-control-fixed';
const MASTER = crypto.createHash('sha256').update(DEVICE).digest();

function derive(dir, n) {
  const salt = Buffer.alloc(9);
  salt[0] = dir; salt.writeBigUInt64BE(BigInt(n), 1);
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
function freePort() {
  return new Promise((resolve, reject) => {
    const s = net.createServer();
    s.once('error', reject);
    s.listen(0, '127.0.0.1', () => { const port = s.address().port; s.close(() => resolve(port)); });
  });
}
async function startRelay() {
  const port = await freePort();
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'l360-relay-push-'));
  const proc = spawn(process.execPath, ['server.js'], {
    cwd: SERVER_DIR,
    env: {
      ...process.env, HOST: '127.0.0.1', PORT: String(port),
      DEVICE_TOKEN: DEVICE, VIEWER_TOKEN: VIEWER, CONTROL_TOKEN: CONTROL,
      CLIP_DIR: path.join(base, 'clips'), STATE_FILE: path.join(base, 'state.json'),
      NTFY: '', MQTT_DISABLED: '1'
    },
    stdio: ['ignore', 'pipe', 'pipe']
  });
  let stderr = '';
  proc.stderr.on('data', d => { stderr += d.toString(); });
  await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error('relay start timeout: ' + stderr)), 8000);
    const onData = d => {
      if (d.toString().includes('relay on')) { clearTimeout(timer); proc.stdout.off('data', onData); resolve(); }
    };
    proc.stdout.on('data', onData);
    proc.once('exit', code => { clearTimeout(timer); reject(new Error('relay exited ' + code + ': ' + stderr)); });
  });
  return {
    port,
    async stop() {
      if (proc.exitCode === null) {
        const exited = new Promise(resolve => proc.once('exit', resolve));
        proc.kill('SIGTERM');
        await Promise.race([exited, new Promise(r => setTimeout(r, 3000))]);
        if (proc.exitCode === null) proc.kill('SIGKILL');
      }
      fs.rmSync(base, { recursive: true, force: true });
    }
  };
}
async function connect(port, token) {
  const ws = new WebSocket(`ws://127.0.0.1:${port}/?token=${token}`);
  const messages = [];
  ws.on('message', (data, isBinary) => {
    if (isBinary) { messages.push({ binary: Buffer.from(data) }); return; }
    try { messages.push(JSON.parse(data.toString())); } catch {}
  });
  await new Promise((resolve, reject) => { ws.once('open', resolve); ws.once('error', reject); });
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

test('fresh viewer gets gps snapshot, initial relayStatus, and push:false loc frames', async () => {
  const relay = await startRelay();
  try {
    const viewer1 = await connect(relay.port, VIEWER);
    const firstSnap = await waitFor(() => viewer1.messages.find(m => m.type === 'snapshot'), 'viewer1 snapshot');
    assert.ok(firstSnap, 'viewer1 snapshot');
    const firstRelay = await waitFor(() => viewer1.messages.find(m => m.type === 'relayStatus'), 'viewer1 relayStatus');
    assert.deepEqual(firstRelay, { type: 'relayStatus', state: 'up' });

    const device = await connect(relay.port, DEVICE);
    const n1 = BigInt(Date.now()) * 1000n + 11n;
    device.ws.send(seal(0, n1, { type: 'loc', lat: 40, lng: -105, dev: 'test-device' }));
    await waitFor(() => viewer1.messages.find(m => m.type === 'loc' && m.lat === 40 && m.lng === -105), 'viewer1 loc');

    const viewer2 = await connect(relay.port, VIEWER);
    const snap = await waitFor(() => viewer2.messages.find(m => m.type === 'snapshot'), 'viewer2 snapshot');
    assert.ok(snap.gps, 'fresh viewer snapshot contains gps');
    assert.equal(snap.gps.lat, 40);
    assert.equal(snap.gps.lng, -105);
    const relayStatus = await waitFor(() => viewer2.messages.find(m => m.type === 'relayStatus'), 'viewer2 relayStatus');
    assert.deepEqual(relayStatus, { type: 'relayStatus', state: 'up' });

    const n2 = n1 + 1n;
    device.ws.send(seal(0, n2, { type: 'loc', lat: 40, lng: -105, push: false, dev: 'test-device' }));
    const loc = await waitFor(() => viewer2.messages.find(m => m.type === 'loc' && m.push === false), 'viewer2 push:false loc');
    assert.equal(loc.lat, 40);
    assert.equal(loc.lng, -105);
    viewer1.ws.close(); viewer2.ws.close(); device.ws.close();
  } finally {
    await relay.stop();
  }
});
