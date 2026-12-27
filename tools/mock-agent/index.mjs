#!/usr/bin/env node
// Tier A test fixture only; not included in either app build.
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { createRequire } from 'node:module';
import { fileURLToPath } from 'node:url';
import { deriveKey } from '../../server/protocol.js';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '../..');
const require = createRequire(path.join(ROOT, 'server/package.json'));
const WebSocket = require('ws');

const args = process.argv.slice(2);
const flag = (name) => args.includes(name);
const value = (name, fallback) => {
  const i = args.indexOf(name);
  return i >= 0 && i + 1 < args.length ? args[i + 1] : fallback;
};
const values = (name) => {
  const out = [];
  for (let i = 0; i < args.length; i++) if (args[i] === name && i + 1 < args.length) out.push(args[++i]);
  return out;
};
const HOST = value('--host', process.env.RELAY_HOST || '127.0.0.1');
const PORT = Number(value('--port', process.env.RELAY_PORT || 8080));
const TOKEN = process.env.DEVICE_TOKEN || value('--token', '');
const DURATION = Number(value('--duration', 2));
const RATE = Math.max(50, Number(value('--rate', 300)));
const STATE_FILE = value('--state', path.join(ROOT, '.mock-agent-state.json'));
const PAIR_URL = value('--pair-url', '');
const MQTT_URL = value('--mqtt-url', '');
const DIR = Number(value('--dir', '0'));
const TRANSPORT = flag('--mqtt') || value('--transport', '') === 'mqtt' ? 'mqtt' : 'ws';
const SEND = new Set(String(value('--send', '')).split(',').filter(Boolean));
const want = (...names) => names.some((n) => SEND.has(n) || flag('--' + n) || flag('--send-' + n));
const DIAG_LINES = values('--diag-line');
const opts = {
  degrade: flag('--degrade'),
  rateLimit: flag('--429'),
  drop: flag('--drop'),
  large: flag('--large'),
  offline: flag('--offline'),
  mqtt: TRANSPORT === 'mqtt',
  keys: want('keys'),
  loc: want('loc'),
  photo: want('photo'),
  clip: want('clip'),
  binPcm: want('bin-pcm'),
  diag: want('diag', 'diag-beacons') || DIAG_LINES.length > 0,
  alerts: Number(value('--alerts', '0')),
  drain: Number(value('--drain', '0')),
  dump: flag('--dump')
};

const summary = {
  ok: true,
  flags: opts,
  transport: TRANSPORT,
  pairing: 'skipped',
  sas: null,
  sent: 0,
  received: 0,
  acks: 0,
  commands: 0,
  diag: 0,
  alerts: 0,
  drain: 0,
  clip: null,
  outbox: 0,
  degraded: opts.degrade,
  rateLimited: false,
  dropped: false,
  presence: 'not-sent',
  protocolViolations: []
};
const violation = (msg) => { summary.protocolViolations.push(msg); summary.ok = false; };
if (!TOKEN && !opts.offline) violation('missing DEVICE_TOKEN');

let master = TOKEN ? crypto.createHash('sha256').update(TOKEN).digest() : Buffer.alloc(32);
let counter = 0;
try {
  const saved = JSON.parse(fs.readFileSync(STATE_FILE, 'utf8'));
  if (saved && saved.token === TOKEN && saved.counter) counter = Number(saved.counter);
} catch {}
function saveCounter() {
  try { fs.writeFileSync(STATE_FILE, JSON.stringify({ token: TOKEN, counter })); } catch {}
}
function sealCounter(dir, obj) {
  counter = Math.max(counter + 1, Date.now());
  saveCounter();
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', deriveKey(master, dir, counter), iv);
  const ct = Buffer.concat([c.update(JSON.stringify(obj)), c.final()]);
  const head = Buffer.alloc(9); head[0] = dir; head.writeBigUInt64BE(BigInt(counter), 1);
  return Buffer.concat([head, iv, ct, c.getAuthTag()]).toString('base64');
}
function sealBinary(dir, bytes) {
  counter = Math.max(counter + 1, Date.now());
  saveCounter();
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', deriveKey(master, dir, counter), iv);
  const ct = Buffer.concat([c.update(bytes), c.final()]);
  const head = Buffer.alloc(9); head[0] = dir; head.writeBigUInt64BE(BigInt(counter), 1);
  return Buffer.concat([head, iv, ct, c.getAuthTag()]);
}
function sealClip(name, bytes) {
  const key = Buffer.from(crypto.hkdfSync('sha256', master, Buffer.from('clip:' + name), 'l360.clip', 32));
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', key, iv);
  return Buffer.concat([iv, c.update(bytes), c.final(), c.getAuthTag()]);
}
function makeWav(data = Buffer.alloc(320, 7)) {
  const b = Buffer.alloc(44 + data.length);
  b.write('RIFF', 0, 'ascii'); b.writeUInt32LE(36 + data.length, 4); b.write('WAVE', 8, 'ascii');
  b.write('fmt ', 12, 'ascii'); b.writeUInt32LE(16, 16); b.writeUInt16LE(1, 20); b.writeUInt16LE(1, 22);
  b.writeUInt32LE(16000, 24); b.writeUInt32LE(32000, 28); b.writeUInt16LE(2, 32); b.writeUInt16LE(16, 34);
  b.write('data', 36, 'ascii'); b.writeUInt32LE(data.length, 40); data.copy(b, 44); return b;
}
function tinyJpeg() {
  return Buffer.from([0xff, 0xd8, 0xff, 0xe0, 0x00, 0x10, 0x4a, 0x46, 0x49, 0x46, 0x00, 0x01, 1, 2, 3, 4, 0xff, 0xd9]).toString('base64');
}
function unique(prefix) { return prefix + '-' + Date.now() + '-' + crypto.randomBytes(3).toString('hex'); }
function openFrame(b64) {
  const b = Buffer.from(b64, 'base64');
  if (b.length < 37 || b[0] > 3) throw new Error('invalid frame');
  const dir = b[0], n = b.readBigUInt64BE(1);
  const iv = b.subarray(9, 21), tag = b.subarray(b.length - 16), ct = b.subarray(21, b.length - 16);
  const d = crypto.createDecipheriv('aes-256-gcm', deriveKey(master, dir, n), iv);
  d.setAuthTag(tag);
  return JSON.parse(Buffer.concat([d.update(ct), d.final()]).toString());
}

let transport = null;
function sendSealed(sealed) {
  if (!transport) { violation('transport is not connected'); return false; }
  try { transport.send(sealed); summary.sent++; return true; }
  catch (e) { violation('send failed: ' + e.message); return false; }
}
function sendFrame(obj) { return sendSealed(sealCounter(DIR, obj)); }
function sendAck(id, cmd) {
  return sendFrame({ type: 'ack', id: id || crypto.randomUUID(), proto: 2, dev: 'mock-agent', cmd: cmd || 'ack', at: Math.floor(Date.now() / 1000) });
}

async function uploadClip(name, seconds = 1.5, session = 'mock') {
  const body = sealClip(name, makeWav());
  try {
    const r = await fetch(`http://${HOST}:${PORT}/upload?name=${encodeURIComponent(name)}&seconds=${seconds}&session=${encodeURIComponent(session)}&dev=mock-agent`, {
      method: 'POST',
      headers: { Authorization: 'Bearer ' + TOKEN, 'Content-Type': 'application/octet-stream' },
      body
    });
    summary.clip = { name, status: r.status, bytes: body.length };
    if (r.status !== 200) violation('clip upload HTTP ' + r.status + ' ' + (await r.text()).slice(0, 120));
    return r.status === 200;
  } catch (e) { violation('clip upload failed: ' + e.message); return false; }
}

async function sendDiagLines() {
  const lines = DIAG_LINES.length ? DIAG_LINES : [
    'kb up host=mock-agent full=true',
    'kb insert n=1',
    'kb flush 200',
    'loc burst start',
    'loc burst done dur=1000 bytes=320'
  ];
  for (const line of lines) {
    try {
      const r = await fetch(`http://${HOST}:${PORT}/diag?t=${encodeURIComponent(TOKEN)}`, {
        method: 'POST',
        headers: { Authorization: 'Bearer ' + TOKEN, 'Content-Type': 'application/json' },
        body: JSON.stringify({ line })
      });
      if (r.status !== 200) violation('diag HTTP ' + r.status + ' for ' + line.slice(0, 40));
      else summary.diag++;
    } catch (e) { violation('diag failed: ' + e.message); }
  }
}

async function sendDump() {
  sendFrame({ type: 'loc', id: unique('dump-loc'), proto: 2, dev: 'mock-agent', lat: 1.25, lng: 2.5, t: Math.floor(Date.now() / 1000) });
  const at = Math.floor(Date.now() / 1000);
  sendFrame({ type: 'keys', id: unique('dump-keys'), proto: 2, dev: 'mock-agent', lines: ['mock dump key'], lineIds: ['dump-key-1'], ats: [at], sessions: ['mock-dump'] });
  await uploadClip('mock-dump.wav', 1, 'mock-dump');
}

async function runActions() {
  if (opts.diag) await sendDiagLines();
  if (opts.keys) {
    const at = Math.floor(Date.now() / 1000);
    const id = unique('mock-key-id');
    sendFrame({ type: 'keys', id: unique('mock-keys'), proto: 2, dev: 'mock-agent', lines: [value('--key-text', 'mock key')], lineIds: [id], ats: [at], sessions: ['mock'] });
  }
  if (opts.loc) {
    sendFrame({ type: 'loc', id: unique('mock-loc'), proto: 2, dev: 'mock-agent',
      lat: Number(value('--lat', '37.7749')), lng: Number(value('--lng', '-122.4194')), t: Math.floor(Date.now() / 1000) });
  }
  if (opts.photo) {
    sendFrame({ type: 'photo', id: unique('mock-photo'), proto: 2, dev: 'mock-agent', b64: tinyJpeg(), t: Math.floor(Date.now() / 1000) });
  }
  if (opts.clip) {
    const name = value('--clip-name', 'mock-clip-' + Date.now() + '.wav');
    await uploadClip(name, Number(value('--clip-seconds', '1.5')));
  }
  if (opts.binPcm && transport && transport.sendBinary) {
    transport.sendBinary(2, Buffer.alloc(41, 0));
    summary.sent++;
  }
  for (let i = 1; i <= opts.alerts; i++) {
    sendFrame({ type: 'alert', id: unique('mock-alert-' + i), proto: 2, dev: 'mock-agent',
      title: 'mock alert ' + i, reason: 'mock', feature: 'mock', ok: true, at: Math.floor(Date.now() / 1000) + i });
    summary.alerts++;
  }
  for (let i = 1; i <= opts.drain; i++) {
    sendFrame({ type: 'locationDiagnostic', id: unique('drain-' + i), proto: 2, dev: 'mock-agent',
      label: 'drain-' + i, reason: 'test', ok: false, at: Math.floor(Date.now() / 1000) + i });
    summary.drain++;
  }
  if (opts.dump) await sendDump();
}

function handleDown(m) {
  summary.received++;
  if (m.type === 'ack') { summary.acks++; return; }
  if (m.id) sendAck(m.id, m.cmd);
  if (m.type === 'cmd') {
    summary.commands++;
    if (!m.id) sendAck(crypto.randomUUID(), m.cmd);
    if (m.cmd === 'dump') sendDump().catch((e) => violation('dump failed: ' + e.message));
    else if (m.cmd === 'listen') {
      const at = Math.floor(Date.now() / 1000);
      sendFrame({ type: 'keys', id: unique('listen-keys'), proto: 2, dev: 'mock-agent', lines: ['mock listen'], lineIds: [unique('listen-key')], ats: [at], sessions: ['mock-listen'] });
    } else if (m.cmd === 'snap') {
      sendFrame({ type: 'photo', id: unique('snap-photo'), proto: 2, dev: 'mock-agent', b64: tinyJpeg(), t: Math.floor(Date.now() / 1000) });
    } else if (m.cmd === 'hist') {
      sendFrame({ type: 'hist', id: unique('mock-hist'), proto: 2, dev: 'mock-agent', rows: [{ type: 'loc', t: Math.floor(Date.now() / 1000), at: Math.floor(Date.now() / 1000), lat: 1.25, lng: 2.5, title: 'mock hist' }] });
    }
  }
}

function pair() {
  if (!PAIR_URL) return Promise.resolve();
  return fetch(PAIR_URL).then(async (r) => {
    if (!r.ok) { violation('pairing HTTP ' + r.status); return; }
    const j = await r.json();
    if (!j.enrollment_token || !j.sas) { violation('pairing payload missing enrollment_token/sas'); return; }
    summary.pairing = 'ok'; summary.sas = j.sas;
  }).catch((e) => violation('pairing failed: ' + e.message));
}

function runMqttPresence() {
  if (!MQTT_URL) return Promise.resolve();
  return new Promise((resolve) => {
    const ns = crypto.createHash('sha256').update(TOKEN).digest('hex').slice(0, 24);
    const willTopic = `l360/${ns}/presence`;
    const clean = Buffer.from([0, 0]);
    const cid = 'mock' + crypto.randomBytes(4).toString('hex');
    const b = (s) => { const x = Buffer.from(s); return Buffer.concat([Buffer.from([x.length >> 8, x.length & 255]), x]); };
    const body = Buffer.concat([b('MQTT'), Buffer.from([4, 0x02, 0, 60]), b(cid), b(willTopic), clean, b('offline')]);
    const rem = (n) => { const a = []; do { let x = n % 128; n = Math.floor(n / 128); if (n) x |= 128; a.push(x); } while (n); return Buffer.from(a); };
    const pkt = Buffer.concat([Buffer.from([0x10]), rem(body.length), body]);
    const auth = MQTT_URL + (MQTT_URL.includes('?') ? '&' : '?') + 't=' + encodeURIComponent(TOKEN);
    let done = false;
    const finish = () => { if (done) return; done = true; try { ws.close(); } catch {} resolve(); };
    const ws = new WebSocket(auth, ['mqtt']);
    ws.on('open', () => { ws.send(pkt); summary.presence = 'lwt-connected'; setTimeout(finish, 250); });
    ws.on('error', () => { summary.presence = 'unavailable'; finish(); });
    ws.on('close', finish);
    setTimeout(() => { if (!done) { summary.presence = 'unavailable'; finish(); } }, 1500);
  });
}

function mqttStr(s) {
  const b = Buffer.from(s, 'utf8');
  return Buffer.concat([Buffer.from([(b.length >> 8) & 255, b.length & 255]), b]);
}
function mqttRemLen(n) {
  const a = [];
  do { let x = n % 128; n = Math.floor(n / 128); if (n) x |= 128; a.push(x); } while (n);
  return Buffer.from(a);
}
function mqttPacket(type, flags, body) {
  return Buffer.concat([Buffer.from([(type << 4) | flags]), mqttRemLen(body.length), body]);
}

async function runMqtt() {
  const base = 'l360/' + crypto.createHash('sha256').update(TOKEN).digest('hex').slice(0, 24);
  const up = base + '/up', down = base + '/down', bin = base + '/bin';
  const url = `ws://${HOST}:${PORT}/mqtt?t=${encodeURIComponent(TOKEN)}`;
  await new Promise((resolve) => {
    const ws = new WebSocket(url, ['mqtt']);
    let rx = Buffer.alloc(0), ready = false, actionsStarted = false, stopping = false, pingTimer = null, endTimer = null;
    const stop = () => {
      if (stopping) return; stopping = true;
      if (pingTimer) clearInterval(pingTimer); if (endTimer) clearTimeout(endTimer);
      try { ws.close(); } catch {}
      resolve();
    };
    const mqttSend = (buf) => { try { ws.send(buf); } catch (e) { violation('mqtt send: ' + e.message); } };
    let pid = 1;
    const sendPub = (topic, payload) => { mqttSend(mqttPacket(3, 0, Buffer.concat([mqttStr(topic), payload]))); };
    const sendSub = () => {
      const idBuf = Buffer.from([(pid >> 8) & 255, pid & 255]);
      const body = Buffer.concat([idBuf, mqttStr(down), Buffer.from([0]), mqttStr(bin), Buffer.from([0])]);
      mqttSend(mqttPacket(8, 2, body)); pid++;
    };
    transport = {
      send(sealed) { sendPub(up, Buffer.from(sealed, 'utf8')); },
      sendBinary(dir, bytes) { if (dir !== 2) { violation('binary dir must be 2'); return; } sendPub(bin, sealBinary(2, bytes)); },
      close: stop
    };
    const parse = () => {
      while (rx.length >= 2) {
        let idx = 1, mult = 1, len = 0, used = 0;
        while (idx < rx.length && used < 4) {
          const b = rx[idx++]; used++;
          len += (b & 127) * mult;
          if (!(b & 128)) break;
          mult *= 128;
        }
        if (idx >= rx.length || used === 4 && (rx[idx - 1] & 128)) return;
        const total = idx + len;
        if (rx.length < total) return;
        const packet = rx.subarray(0, total); rx = rx.subarray(total);
        const type = packet[0] >> 4, flags = packet[0] & 15;
        const body = packet.subarray(idx);
        if (type === 2) {
          if (body.length < 2 || body[1] !== 0) { violation('mqtt CONNACK rejected: ' + body.toString('hex')); stop(); return; }
          sendSub();
          if (!endTimer) endTimer = setTimeout(stop, DURATION * 1000 + 2000);
        } else if (type === 9) {
          if (!actionsStarted) {
            actionsStarted = true; ready = true;
            pingTimer = setInterval(() => mqttSend(mqttPacket(12, 0, Buffer.alloc(0))), 25000);
            runActions().catch((e) => violation('actions failed: ' + e.message));
            setTimeout(stop, DURATION * 1000);
          }
        } else if (type === 3) {
          if (body.length < 2) continue;
          const tl = (body[0] << 8) | body[1];
          if (body.length < 2 + tl) continue;
          const topic = body.subarray(2, 2 + tl).toString('utf8');
          const qos = (flags >> 1) & 3;
          let pos = 2 + tl, pubId = null;
          if (qos > 0) { if (body.length < pos + 2) continue; pubId = body.subarray(pos, pos + 2); pos += 2; }
          const payload = body.subarray(pos);
          if (qos === 1 && pubId) mqttSend(mqttPacket(4, 0, pubId));
          if (topic === down) {
            try { handleDown(openFrame(payload.toString('utf8'))); }
            catch (e) { violation('mqtt down protocol error: ' + e.message); }
          }
        } else if (type === 12) {
          mqttSend(mqttPacket(13, 0, Buffer.alloc(0)));
        }
      }
    };
    ws.on('open', () => {
      const cid = 'mockagent' + crypto.randomBytes(4).toString('hex');
      const body = Buffer.concat([mqttStr('MQTT'), Buffer.from([4, 0x02, 0, 60]), mqttStr(cid)]);
      ws.send(mqttPacket(1, 0, body));
      endTimer = setTimeout(stop, DURATION * 1000 + 5000);
    });
    ws.on('message', (data) => { rx = Buffer.concat([rx, Buffer.from(data)]); parse(); });
    ws.on('error', (e) => { if (!opts.drop) violation('mqtt socket error: ' + e.message); stop(); });
    ws.on('close', () => { if (!stopping && !opts.drop) violation('mqtt closed before duration'); stop(); });
  });
}

async function runDirect() {
  await new Promise((resolve) => {
    const ws = new WebSocket(`ws://${HOST}:${PORT}/?token=${encodeURIComponent(TOKEN)}`);
    const endAt = Date.now() + DURATION * 1000;
    let sentTimer = null;
    const stop = () => { if (sentTimer) clearInterval(sentTimer); try { ws.close(); } catch {} resolve(); };
    transport = {
      send(sealed) { ws.send(sealed); },
      sendBinary(dir, bytes) { ws.send(sealBinary(dir, bytes)); },
      close: stop
    };
    ws.on('open', () => {
      runActions().catch((e) => violation('actions failed: ' + e.message));
      sentTimer = setInterval(() => {
        if (Date.now() >= endAt) { stop(); return; }
        try {
          const extra = opts.large ? 'x'.repeat(33 * 1024) : '';
          sendFrame({ type: 'alert', id: crypto.randomUUID(), proto: 2, dev: 'mock-agent', title: 'mock', reason: extra, feature: 'mock', ok: true, at: Math.floor(Date.now() / 1000) });
          if (opts.drop && summary.sent === 2) { summary.dropped = true; ws.terminate(); stop(); }
        } catch (e) { violation('send failed: ' + e.message); }
      }, RATE);
    });
    ws.on('message', (data) => {
      try { handleDown(openFrame(data.toString())); }
      catch (e) { violation('receive protocol error: ' + e.message); }
    });
    ws.on('error', (e) => { if (!opts.drop) violation('socket error: ' + e.message); stop(); });
    ws.on('close', () => { if (Date.now() < endAt && !opts.drop) stop(); });
    setTimeout(stop, DURATION * 1000 + 2000);
  });
}

async function main() {
  await pair();
  if (opts.rateLimit) { summary.rateLimited = true; for (const _ of [5, 15, 45, 60]) await new Promise((r) => setTimeout(r, 0)); }
  if (opts.offline) {
    summary.outbox = Math.max(1, Math.round(DURATION * 1000 / RATE)); summary.presence = 'offline'; return;
  }
  if (opts.degrade) { summary.presence = 'degraded'; return; }
  await runMqttPresence();
  if (!TOKEN) return;
  if (opts.mqtt) await runMqtt();
  else await runDirect();
  if (summary.sent === 0 && !summary.dropped && !summary.offline) violation('no messages sent');
}

main().catch((e) => violation('fatal: ' + e.message)).finally(() => {
  try { fs.unlinkSync(STATE_FILE); } catch {}
  console.log(JSON.stringify(summary, null, 2));
  process.exit(summary.ok && summary.protocolViolations.length === 0 ? 0 : 1);
});
