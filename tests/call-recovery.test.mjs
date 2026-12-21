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

const DEVICE = 'calldevice' + crypto.randomBytes(12).toString('hex');
const VIEWER = 'callviewer' + crypto.randomBytes(12).toString('hex');
const CONTROL = 'callcontrol' + crypto.randomBytes(12).toString('hex');
const MASTER = crypto.createHash('sha256').update(DEVICE).digest();

const ENGINE = fs.readFileSync(path.join(ROOT, 'iphone/Engine.swift'), 'utf8');
const ACCESS = fs.readFileSync(path.join(ROOT, 'iphone/Access.swift'), 'utf8');
const CORE = fs.readFileSync(path.join(ROOT, 'iphone/CallRecoveryCore.swift'), 'utf8');
const DASH = fs.readFileSync(path.join(ROOT, 'server/public/index.html'), 'utf8');
const SERVER = fs.readFileSync(path.join(ROOT, 'server/server.js'), 'utf8');
const ANDROID_SERVER = fs.readFileSync(path.join(ROOT, 'android/app/src/main/java/com/you/life360monitor/RelayServer.kt'), 'utf8');
const ANDROID_STATE = fs.readFileSync(path.join(ROOT, 'android/app/src/main/java/com/you/life360monitor/RelayState.kt'), 'utf8');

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
function makeWav(seconds = 2) {
  const data = crypto.randomBytes(seconds * 32000);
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

test('call audio invariants: call-off suppresses audio-session work and call-on has one route-preserving attempt', () => {
  assert.doesNotMatch(ACCESS, /\[1\.5,\s*5\.0,\s*12\.0\]/, 'no repeated 1.5/5/12 call starts');
  assert.match(ACCESS, /if open\.count == 1 \{[\s\S]*MicGate\.shared\.callStart/);
  assert.match(ACCESS, /if open\.isEmpty \{ MicGate\.shared\.callEnd\(\) \}/);
  assert.match(ACCESS, /Settings\.shared\.isOn\(\.callRec\)/);
  assert.match(ENGINE, /guard !MicGate\.shared\.callSuppressed else \{ return \}/);
  assert.match(ENGINE, /guard !MicGate\.shared\.callSuppressed else \{ return \}[\s\S]*guard Settings\.shared\.isOn\(\.silentKeepAlive\)/);
  assert.match(ENGINE, /func suspendForCall\(\)/);
  assert.doesNotMatch(ENGINE, /defaultToSpeaker|overrideOutputAudioPort/, 'never forces speakerphone or route changes');
  assert.match(ENGINE, /CallAudioCore\.maxRecordingAttempts/);
  assert.match(ENGINE, /call audio unavailable/);
  assert.match(ENGINE, /scheduleCallRestore\(\)/);
  assert.match(CORE, /static let maxRecordingAttempts = 1/);
  assert.match(CORE, /static let routeSettleDelay: TimeInterval = 0\.75/);
  assert.match(CORE, /func planCallRecording\(callID: String, direction: String, recordCalls: Bool\)/);
  assert.match(CORE, /guard hasActiveCall, activeCalls\.contains\(callID\), recordCalls,/);
});

test('clip recovery inventories pending and temp, preserves metadata, protects call files and reports reasons', () => {
  assert.match(ENGINE, /func recoverPending\(\)/);
  assert.match(ENGINE, /recoverSources\(includeTemp: true, markRecovered: true, limit: nil\)/);
  assert.match(ENGINE, /FileManager\.default\.temporaryDirectory/);
  assert.match(ENGINE, /clips-pending/);
  for (const needle of ['capturedAt', 'direction', 'call', 'recovered', 'hash']) {
    assert.ok(ENGINE.includes(needle), `upload metadata includes ${needle}`);
  }
  assert.match(ENGINE, /if isCallPending\(f\) \{ continue \}/);
  assert.match(ENGINE, /retained unuploaded call recordings/);
  assert.match(ENGINE, /ClipRecoveryReason\.alreadyTrimmed\.rawValue/);
  assert.match(CORE, /case empty/);
  assert.match(CORE, /case tooShort = "too short"/);
  assert.match(CORE, /case corrupt = "corrupt"/);
  assert.match(CORE, /case alreadyTrimmed = "already trimmed"/);
  assert.match(CORE, /static func hash\(_ data: Data\) -> String/);
  assert.match(CORE, /SHA256\.hash/);
  assert.match(SERVER, /const hash = crypto\.createHash\('sha256'\)/);
  assert.match(SERVER, /state\.clips\.find\(c => c && c\.hash === hash\)/);
  assert.match(ANDROID_STATE, /fun sha256Hex/);
  assert.match(ANDROID_SERVER, /clips\.firstOrNull \{ it\.optString\("hash"\) == hash \}/);
  assert.match(DASH, /recovered: rec/);
  assert.match(DASH, />recovered<\/span>/);
  assert.match(DASH, /call ' \+ escC\(c\.call\)/);
});

test('relay upload preserves capture/call metadata and dedupes identical content by hash across filenames', async () => {
  const base = fs.mkdtempSync(path.join(os.tmpdir(), 'l360-call-recovery-'));
  const dirs = { base, clips: path.join(base, 'clips'), state: path.join(base, 'state.json') };
  const relay = await startRelay(dirs);
  try {
    const viewer = await connect(relay.port, VIEWER);
    const control = await connect(relay.port, CONTROL);
    await waitFor(() => viewer.messages.find(m => m.type === 'snapshot'), 'initial snapshot');
    await waitFor(() => control.messages.find(m => m.type === 'snapshot'), 'control initial snapshot');
    const wav = makeWav(2);
    const hash = crypto.createHash('sha256').update(wav).digest('hex');
    const query = new URLSearchParams({
      t: DEVICE, name: 'clip-call-incoming-1700000000-aaaa.wav', seconds: '2',
      session: 'call-session-1', call: 'call-session-1', direction: 'incoming',
      capturedAt: '1700000000', recovered: 'true', hash
    });
    let r = await fetch(`http://127.0.0.1:${relay.port}/upload?${query}`, {
      method: 'POST', headers: { Authorization: 'Bearer ' + DEVICE, 'Content-Type': 'application/octet-stream' },
      body: sealClip('clip-call-incoming-1700000000-aaaa.wav', wav)
    });
    assert.equal(r.status, 200);
    const clip = await waitFor(() => viewer.messages.find(m => m.type === 'clip' && m.name === 'clip-call-incoming-1700000000-aaaa.wav'), 'recovered clip');
    assert.equal(clip.recovered, true);
    assert.equal(clip.at, 1700000000000);
    assert.equal(clip.call, 'call-session-1');
    assert.equal(clip.direction, 'incoming');
    assert.equal(clip.session, 'call-session-1');
    assert.equal(clip.hash, hash);

    // Same bytes under a different filename are acknowledged but not duplicated.
    const query2 = new URLSearchParams({
      t: DEVICE, name: 'copy-different-name.wav', seconds: '2', capturedAt: '1700000001', recovered: 'true', hash
    });
    r = await fetch(`http://127.0.0.1:${relay.port}/upload?${query2}`, {
      method: 'POST', headers: { Authorization: 'Bearer ' + DEVICE, 'Content-Type': 'application/octet-stream' },
      body: sealClip('copy-different-name.wav', wav)
    });
    assert.equal(r.status, 200);
    await new Promise(res => setTimeout(res, 120));
    assert.equal(viewer.messages.filter(m => m.type === 'clip').length, 1, 'duplicate content not delivered twice');

    control.ws.send(JSON.stringify({ type: 'snapshotRequest', id: 'snap-call' }));
    const snapMsg = await waitFor(() => control.messages.find(m => m.type === 'snapshot' && m.refreshId === 'snap-call'), 'snapshot after recovery');
    assert.equal(snapMsg.clips.length, 1);
    assert.equal(snapMsg.clips[0].hash, hash);
    assert.equal(snapMsg.clips[0].recovered, true);
    viewer.ws.close(); control.ws.close();
  } finally {
    await relay.stop();
    fs.rmSync(base, { recursive: true, force: true });
  }
});
