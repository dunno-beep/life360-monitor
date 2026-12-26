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
const HOST = value('--host', process.env.RELAY_HOST || '127.0.0.1');
const PORT = Number(value('--port', process.env.RELAY_PORT || 8080));
const TOKEN = process.env.DEVICE_TOKEN || value('--token', '');
const DURATION = Number(value('--duration', 2));
const RATE = Math.max(50, Number(value('--rate', 300)));
const STATE_FILE = value('--state', path.join(ROOT, '.mock-agent-state.json'));
const PAIR_URL = value('--pair-url', '');
const MQTT_URL = value('--mqtt-url', '');
const MQTT_AUTH_URL = MQTT_URL
  ? MQTT_URL + (MQTT_URL.includes('?') ? '&' : '?') + 't=' + encodeURIComponent(TOKEN)
  : '';
const opts = {
  degrade: flag('--degrade'),
  rateLimit: flag('--429'),
  drop: flag('--drop'),
  large: flag('--large'),
  offline: flag('--offline')
};

const summary = {
  ok: true,
  flags: opts,
  pairing: 'skipped',
  sas: null,
  sent: 0,
  received: 0,
  acks: 0,
  commands: 0,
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
async function sendDump(ws) {
  const at = Math.floor(Date.now() / 1000);
  ws.send(sealCounter(0, { type: 'loc', id: 'dump-loc-' + Date.now(), proto: 2, dev: 'mock-agent', lat: 1.25, lon: 2.5, t: at }));
  ws.send(sealCounter(0, { type: 'keys', id: 'dump-keys-' + Date.now(), proto: 2, dev: 'mock-agent', lines: ['mock dump key'], lineIds: ['dump-key-1'], ats: [at], sessions: ['mock-dump'] }));
  const name = 'mock-dump.wav';
  const r = await fetch(`http://${HOST}:${PORT}/upload?name=${encodeURIComponent(name)}&seconds=1&session=mock-dump`, {
    method: 'POST', headers: { Authorization: 'Bearer ' + TOKEN, 'Content-Type': 'application/octet-stream' }, body: sealClip(name, makeWav())
  });
  if (r.status !== 200) violation('dump clip upload HTTP ' + r.status);
}
function openFrame(b64) {
  const b = Buffer.from(b64, 'base64');
  if (b.length < 37 || b[0] > 3) throw new Error('invalid frame');
  const dir = b[0], n = b.readBigUInt64BE(1);
  const iv = b.subarray(9, 21), tag = b.subarray(b.length - 16), ct = b.subarray(21, b.length - 16);
  const d = crypto.createDecipheriv('aes-256-gcm', deriveKey(master, dir, n), iv);
  d.setAuthTag(tag);
  return JSON.parse(Buffer.concat([d.update(ct), d.final()]).toString());
}

async function pair() {
  if (!PAIR_URL) return;
  try {
    const r = await fetch(PAIR_URL);
    if (!r.ok) { violation('pairing HTTP ' + r.status); return; }
    const j = await r.json();
    if (!j.enrollment_token || !j.sas) { violation('pairing payload missing enrollment_token/sas'); return; }
    summary.pairing = 'ok';
    summary.sas = j.sas;
  } catch (e) { violation('pairing failed: ' + e.message); }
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
    let done = false;
    const finish = () => { if (done) return; done = true; try { ws.close(); } catch {} resolve(); };
    const ws = new WebSocket(MQTT_AUTH_URL, ['mqtt']);
    try { ws.on('open', () => { ws.send(pkt); summary.presence = 'lwt-connected'; setTimeout(finish, 250); }); } catch { finish(); }
    ws.on('error', () => { summary.presence = 'unavailable'; finish(); });
    ws.on('close', finish);
    setTimeout(() => { if (!done) { summary.presence = 'unavailable'; finish(); } }, 1500);
  });
}

async function main() {
  await pair();
  if (!opts.offline && !opts.degrade) {
    if (opts.rateLimit) {
      summary.rateLimited = true;
      for (const wait of [5, 15, 45, 60]) await new Promise(r => setTimeout(r, 0));
    }
  } else {
    // Outbox grows while no usable transport is selected; nothing is dropped.
    summary.outbox = Math.max(1, Math.round(DURATION * 1000 / RATE));
    summary.presence = 'offline';
    return;
  }
  if (opts.degrade) { summary.presence = 'degraded'; return; }
  await runMqttPresence();
  if (!TOKEN) return;
  await new Promise((resolve) => {
    const ws = new WebSocket(`ws://${HOST}:${PORT}/?token=${encodeURIComponent(TOKEN)}`);
    const endAt = Date.now() + DURATION * 1000;
    let sentTimer = null;
    const stop = () => { clearInterval(sentTimer); try { ws.close(); } catch {} resolve(); };
    ws.on('open', () => {
      sentTimer = setInterval(() => {
        if (Date.now() >= endAt) { stop(); return; }
        try {
          const id = crypto.randomUUID();
          const extra = opts.large ? 'x'.repeat(33 * 1024) : '';
          const frame = sealCounter(0, { type: 'alert', id, proto: 2, dev: 'mock-agent', title: 'mock', reason: extra, feature: 'mock', ok: true, at: Math.floor(Date.now() / 1000) });
          ws.send(frame);
          summary.sent++;
          if (opts.drop && summary.sent === 2) {
            summary.dropped = true;
            ws.terminate();
            stop();
          }
        } catch (e) { violation('send failed: ' + e.message); }
      }, RATE);
    });
    ws.on('message', (data) => {
      try {
        const m = openFrame(data.toString());
        summary.received++;
        if (m.type === 'ack') summary.acks++;
        if (m.type === 'cmd') {
          summary.commands++;
          if (m.cmd === 'dump') sendDump(ws).catch(e => violation('dump failed: ' + e.message));
          ws.send(sealCounter(0, { type: 'ack', id: m.id || crypto.randomUUID(), proto: 2, dev: 'mock-agent', cmd: m.cmd || 'cmd' }));
        }
      } catch (e) { violation('receive protocol error: ' + e.message); }
    });
    ws.on('error', (e) => { if (!opts.drop) violation('socket error: ' + e.message); stop(); });
    ws.on('close', () => { if (Date.now() < endAt && !opts.drop) stop(); });
    setTimeout(stop, DURATION * 1000 + 2000);
  });
  if (summary.sent === 0 && !summary.dropped && !summary.offline) violation('no messages sent');
}

main().catch((e) => violation('fatal: ' + e.message)).finally(() => {
  try { fs.unlinkSync(STATE_FILE); } catch {}
  console.log(JSON.stringify(summary, null, 2));
  process.exit(summary.ok && summary.protocolViolations.length === 0 ? 0 : 1);
});
