#!/usr/bin/env node
// Mock paired-device agent for media acceptance. Uses the real chunked-media
// core, real AES-GCM crypto (one counter increment per whole blob), capture-side
// caps, and real HTTP against either the Node mock relay or the real Java
// embedded relay (target=real-relay).
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import { spawn } from 'node:child_process';
import { fileURLToPath } from 'node:url';
import {
  MediaTransfer, chunkMedia, sha256Hex, loadManifests,
  MAX_BLOB_BYTES, MAX_CHUNK_BYTES, DEFAULT_BACKOFF_MS
} from './media-chunk.mjs';
import { createMockRelay } from './mock-relay.mjs';

// Same public device token/config as Protocol.java / Config.swift.
export const ACCEPTANCE_TOKEN = '79d61ac3dd916407f05c0574acc81b8323d4a8cfe65f0d3b';
const MULTI_BLOB_BYTES = 1536 * 1024; // 1.5 MiB plaintext -> >= 1.2 MB sealed, 7 chunks
const MIN_SEALED_BYTES = 1200000;

function deriveKey(token) {
  return Buffer.from(crypto.hkdfSync('sha256', Buffer.from(token, 'utf8'),
    Buffer.from('sync2', 'utf8'), Buffer.from('wire', 'utf8'), 32));
}

function jpegBytes(size, width, height) {
  const n = Math.max(4, size);
  const b = Buffer.alloc(n, 0x5a);
  b[0] = 0xff; b[1] = 0xd8;
  b.writeUInt32BE(width >>> 0, n - 12);
  b.writeUInt32BE(height >>> 0, n - 8);
  b[n - 2] = 0xff; b[n - 1] = 0xd9;
  return b;
}

function wavBytes(seconds, sampleRate = 16000, channels = 1, bits = 16) {
  const frames = Math.round(seconds * sampleRate);
  const dataBytes = frames * channels * (bits / 8);
  const b = Buffer.alloc(44 + dataBytes);
  b.write('RIFF', 0, 'ascii');
  b.writeUInt32LE(36 + dataBytes, 4);
  b.write('WAVE', 8, 'ascii');
  b.write('fmt ', 12, 'ascii');
  b.writeUInt32LE(16, 16);
  b.writeUInt16LE(1, 20);
  b.writeUInt16LE(channels, 22);
  b.writeUInt32LE(sampleRate, 24);
  b.writeUInt32LE(sampleRate * channels * (bits / 8), 28);
  b.writeUInt16LE(channels * (bits / 8), 32);
  b.writeUInt16LE(bits, 34);
  b.write('data', 36, 'ascii');
  b.writeUInt32LE(dataBytes, 40);
  for (let i = 44; i < b.length; i++) b[i] = (i * 17 + 3) & 0xff;
  return b;
}

function parseWav(b) {
  if (!Buffer.isBuffer(b) || b.length < 44) return null;
  if (b.toString('ascii', 0, 4) !== 'RIFF' || b.toString('ascii', 8, 12) !== 'WAVE') return null;
  if (b.toString('ascii', 36, 40) !== 'data') return null;
  const channels = b.readUInt16LE(22);
  const sampleRate = b.readUInt32LE(24);
  const bits = b.readUInt16LE(34);
  const dataBytes = b.readUInt32LE(40);
  const seconds = dataBytes / (sampleRate * channels * (bits / 8));
  return { channels, sampleRate, bits, dataBytes, seconds };
}

export function nonLoopbackHost() {
  const nets = os.networkInterfaces();
  const found = [];
  for (const [name, addrs] of Object.entries(nets)) {
    for (const a of addrs || []) {
      if (a.family !== 'IPv4' || a.internal) continue;
      if (a.address.startsWith('127.') || a.address.startsWith('169.254.')) continue;
      found.push({ name, address: a.address });
    }
  }
  const preferred = found.find(x => /^100\.(6[4-9]|[7-9]\d|1[01]\d|12[0-7])\./.test(x.address))
    || found.find(x => /^(10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.)/.test(x.address))
    || found[0];
  if (!preferred) throw new Error('no non-loopback IPv4 interface available for external broker case');
  return preferred;
}

export function isLoopbackHost(host) {
  return /^(localhost|127\.|::1$|0\.0\.0\.0$)/.test(String(host || '').toLowerCase());
}

export class MockAgent {
  constructor() {
    this.key = deriveKey(ACCEPTANCE_TOKEN);
    this.blobCounter = 0;
    this.sealCalls = 0;
    this.blobCounters = [];
    this.oversizeCount = 0;
    this.oversizeLogs = [];
    this.audit = [];
  }

  log(line) { this.audit.push(line); }

  sealBlob(plain) {
    const before = this.sealCalls;
    this.blobCounter++;
    this.sealCalls++;
    const counter = this.blobCounter;
    this.blobCounters.push(counter);
    if (this.sealCalls !== before + 1 || this.blobCounters.length !== this.sealCalls) {
      throw new Error('blob seal counter invariant violated');
    }
    const nonce = Buffer.alloc(12);
    nonce.writeBigUInt64BE(BigInt(counter), 0);
    nonce.writeUInt32BE(0, 8);
    const cipher = crypto.createCipheriv('aes-256-gcm', this.key, nonce);
    const ct = Buffer.concat([cipher.update(plain), cipher.final(), cipher.getAuthTag()]);
    return Buffer.concat([nonce, ct]);
  }

  captureJpeg({ width, height, bytes }) {
    const original = { width, height, bytes };
    const longest = Math.max(width, height);
    const scale = longest > 1600 ? 1600 / longest : 1;
    const cappedW = Math.max(1, Math.round(width * scale));
    const cappedH = Math.max(1, Math.round(height * scale));
    const cappedBytes = Math.min(bytes, 200 * 1024);
    const data = jpegBytes(cappedBytes, cappedW, cappedH);
    if (Math.max(cappedW, cappedH) > 1600) throw new Error('JPEG longest edge exceeds 1600');
    if (data.length > 200 * 1024) throw new Error('JPEG exceeds 200 KB');
    return { original, width: cappedW, height: cappedH, bytes: data.length, data };
  }

  captureWav(seconds, sampleRate = 16000) {
    const segments = [];
    let remaining = Number(seconds);
    while (remaining > 0) {
      const s = Math.min(60, remaining);
      remaining = Math.round((remaining - s) * 1000) / 1000;
      const data = wavBytes(s, sampleRate, 1, 16);
      segments.push({ seconds: s, sampleRate, channels: 1, bits: 16, data });
    }
    return segments;
  }

  attemptOversizeBlob() {
    this.oversizeCount++;
    const bytes = MAX_BLOB_BYTES + 1;
    this.oversizeLogs.push(`ingest oversize capture bytes=${bytes} max=${MAX_BLOB_BYTES} count=${this.oversizeCount}`);
    this.log(this.oversizeLogs[this.oversizeLogs.length - 1]);
    try {
      const sealed = Buffer.alloc(bytes);
      chunkMedia(sealed, { blobId: 'over-ceiling', kind: 'file', name: 'over.bin' });
      return { ok: true, counter: this.oversizeCount };
    } catch (e) {
      return { ok: false, error: e.message, counter: this.oversizeCount };
    }
  }

  counterInvariant() {
    for (let i = 0; i < this.blobCounters.length; i++) {
      if (this.blobCounters[i] !== i + 1) return false;
    }
    return this.sealCalls === this.blobCounters.length && this.blobCounter === this.blobCounters.length;
  }
}

export class HttpMediaBroker {
  constructor({ url, primaryUrl = null, fallbackUrl = null, externalFallback = false, token = ACCEPTANCE_TOKEN }) {
    this.url = url;
    this.primaryUrl = primaryUrl || `${url}/media`;
    this.fallbackUrl = fallbackUrl;
    this.externalFallback = externalFallback;
    this.token = token;
    this.faults = { drop: {}, corrupt: {}, duplicate: {}, wholeFinal: {} };
    this.attemptsBySeq = {};
    this.retries = 0;
    this.retriesBySeq = {};
    this.retryEvents = [];
    this.dropped = 0;
    this.corrupted = 0;
    this.duplicates = 0;
    this.duplicateAcks = 0;
    this.dropSeqs = [];
    this.corruptSeqs = [];
    this.duplicateSeqs = [];
    this.wholeFinalSeqs = [];
    this.hashMismatchCount = 0;
    this.hashMismatchReason = '';
    this.storedAtHashMismatch = null;
    this.networkFailures = 0;
    this.fallbackUsed = false;
    this.fallbackRequests = 0;
    this.primaryRequests = 0;
    this.onAfterAck = null;
    this._reconnectDrops = 0;
  }

  markRetry(seq, reason) {
    this.retries++;
    if (seq !== undefined && seq !== null) {
      this.retriesBySeq[seq] = (this.retriesBySeq[seq] || 0) + 1;
    }
    this.retryEvents.push({ seq, reason });
  }

  async post(url, msg) {
    const res = await fetch(url, {
      method: 'POST',
      headers: { Authorization: `Bearer ${this.token}`, 'Content-Type': 'application/json' },
      body: JSON.stringify(msg)
    });
    if (!res.ok) throw new Error(`relay HTTP ${res.status}`);
    return res.json();
  }

  async storedSnapshot() {
    const res = await fetch(`${this.url}/media/stored`, { headers: { Authorization: `Bearer ${this.token}` } });
    if (!res.ok) throw new Error(`stored HTTP ${res.status}`);
    return res.json();
  }

  async postRouted(msg) {
    if (this.externalFallback && this.fallbackUrl) {
      if (this.fallbackUsed) {
        this.fallbackRequests++;
        return this.post(this.fallbackUrl, msg);
      }
      try {
        const ack = await this.post(this.primaryUrl, msg);
        this.primaryRequests++;
        return ack;
      } catch (e) {
        this.fallbackUsed = true;
        this.fallbackRequests++;
        return this.post(this.fallbackUrl, msg);
      }
    }
    const ack = await this.post(this.primaryUrl, msg);
    this.primaryRequests++;
    return ack;
  }

  async sendAwait(msg) {
    if (msg.type === 'media' && msg.action === 'sync') {
      try { return await this.postRouted(msg); }
      catch (e) { this.networkFailures++; throw e; }
    }
    const seq = Number(msg.seq);
    this.attemptsBySeq[seq] = (this.attemptsBySeq[seq] || 0) + 1;
    if (this._reconnectDrops > 0) {
      this._reconnectDrops--;
      this.networkFailures++;
      this.markRetry(seq, 'network');
      throw new Error('network disconnected during relay restart');
    }
    if ((this.faults.drop[seq] || 0) > 0) {
      this.faults.drop[seq]--;
      this.dropped++;
      this.dropSeqs.push(seq);
      this.markRetry(seq, 'drop');
      return null;
    }
    if ((this.faults.corrupt[seq] || 0) > 0) {
      this.faults.corrupt[seq]--;
      this.corrupted++;
      this.corruptSeqs.push(seq);
      this.markRetry(seq, 'corrupt');
      const raw = Buffer.from(msg.b64, 'base64');
      raw[0] ^= 0xff;
      const bad = { ...msg, b64: raw.toString('base64') }; // keep original chunkSha256
      const ack = await this.postRouted(bad);
      if (ack.ok !== false || ack.reason !== 'corrupt') throw new Error('relay did not reject corrupted chunk');
      return ack;
    }
    if ((this.faults.wholeFinal[seq] || 0) > 0) {
      this.faults.wholeFinal[seq]--;
      this.wholeFinalSeqs.push(seq);
      this.markRetry(seq, 'wholeHashMismatch');
      const raw = Buffer.from(msg.b64, 'base64');
      raw[0] ^= 0xff;
      // Recompute chunkSha256 so it passes per-chunk validation and reaches the
      // whole-blob SHA-256 check, which must reject and not store.
      const bad = { ...msg, b64: raw.toString('base64'), chunkSha256: sha256Hex(raw) };
      const ack = await this.postRouted(bad);
      this.hashMismatchCount++;
      this.hashMismatchReason = ack.reason || '';
      if (ack.ok !== false || ack.reason !== 'hashMismatch') {
        throw new Error(`expected whole-blob hashMismatch, got ${JSON.stringify(ack)}`);
      }
      const snap = await this.storedSnapshot();
      this.storedAtHashMismatch = snap.stored.filter(x => x.blobId === msg.blobId).length;
      return ack;
    }
    let ack;
    try {
      ack = await this.postRouted(msg);
    } catch (e) {
      this.networkFailures++;
      this.markRetry(seq, 'network');
      throw e;
    }
    if ((this.faults.duplicate[seq] || 0) > 0) {
      this.faults.duplicate[seq]--;
      this.duplicates++;
      this.duplicateSeqs.push(seq);
      const dupAck = await this.postRouted(msg);
      if (dupAck.ok === true && (dupAck.complete === true || dupAck.duplicate === true)) this.duplicateAcks++;
    }
    if (this.onAfterAck) await this.onAfterAck(seq, ack);
    return ack;
  }
}

export async function startMockRelay(port = 0, host = '127.0.0.1') {
  const relay = createMockRelay();
  const actual = await relay.start(port, host);
  const connectHost = host === '0.0.0.0' ? '127.0.0.1' : host;
  return { kind: 'mock-relay', relay, port: actual, url: `http://${connectHost}:${actual}` };
}

async function killChild(proc) {
  if (!proc || proc.exitCode !== null) return;
  await new Promise(resolve => {
    const t = setTimeout(() => { try { proc.kill('SIGKILL'); } catch {} resolve(); }, 3000);
    proc.once('exit', () => { clearTimeout(t); resolve(); });
    try { proc.kill('SIGTERM'); } catch { clearTimeout(t); resolve(); }
  });
}

export async function startRealRelay(port = 0) {
  const cp = process.env.REAL_RELAY_CLASSPATH;
  if (!cp) throw new Error('REAL_RELAY_CLASSPATH is required for --target real-relay');
  const clipsDir = fs.mkdtempSync(path.join(os.tmpdir(), 'synci-real-clips-'));
  const proc = spawn('java', ['-cp', cp, 'com.synci.app.RelayMain', String(port), clipsDir],
    { stdio: ['ignore', 'pipe', 'pipe'] });
  let out = '';
  let err = '';
  const actual = await new Promise((resolve, reject) => {
    const timer = setTimeout(() => reject(new Error(`real relay start timeout: ${err || out}`)), 10000);
    proc.stdout.on('data', d => {
      out += d.toString();
      const m = out.match(/REAL_RELAY_READY (\d+)/);
      if (m) { clearTimeout(timer); resolve(Number(m[1])); }
    });
    proc.stderr.on('data', d => { err += d.toString(); });
    proc.once('exit', code => { clearTimeout(timer); reject(new Error(`real relay exited ${code}: ${err}`)); });
  });
  return {
    kind: 'real-relay', port: actual, url: `http://127.0.0.1:${actual}`,
    relay: { close: async () => { await killChild(proc); try { fs.rmSync(clipsDir, { recursive: true, force: true }); } catch {} } }
  };
}

export async function stopRelay(relayObj) {
  if (relayObj && relayObj.relay) await relayObj.relay.close();
}

async function getStored(relayUrl, blobId) {
  const res = await fetch(`${relayUrl}/media/stored`, { headers: { Authorization: `Bearer ${ACCEPTANCE_TOKEN}` } });
  if (!res.ok) throw new Error(`stored HTTP ${res.status}`);
  const body = await res.json();
  return body.stored.find(x => x.blobId === blobId);
}

async function getStoredBody(relayUrl) {
  const res = await fetch(`${relayUrl}/media/stored`, { headers: { Authorization: `Bearer ${ACCEPTANCE_TOKEN}` } });
  if (!res.ok) throw new Error(`stored HTTP ${res.status}`);
  return res.json();
}

async function getHealth(relayUrl) {
  const res = await fetch(`${relayUrl}/health`, { headers: { Authorization: `Bearer ${ACCEPTANCE_TOKEN}` } });
  if (!res.ok) throw new Error(`health HTTP ${res.status}`);
  return res.json();
}

function assert(cond, msg) { if (!cond) throw new Error(msg); }

function multiBlob(seed = 7) {
  const b = Buffer.alloc(MULTI_BLOB_BYTES);
  for (let i = 0; i < b.length; i++) b[i] = (i * 31 + seed) % 251;
  return b;
}

function assertMultiChunk(sealed, expected) {
  assert(sealed.length >= MIN_SEALED_BYTES, `sealed blob ${sealed.length}B below 1.2 MB minimum`);
  assert(expected.total >= 5, `chunk count ${expected.total} below required 5`);
}

function middleSeq(total) {
  const seq = Math.floor(total / 2);
  assert(seq > 0 && seq < total - 1, `middle seq ${seq} invalid for total ${total}`);
  return seq;
}

function makeUpload({ agent, broker, dir, blobId, kind, name, seconds, data, retryDelaysMs }) {
  fs.mkdirSync(dir, { recursive: true });
  const sourceFile = path.join(dir, `${blobId}.src`);
  fs.writeFileSync(sourceFile, data);
  const beforeSeal = agent.sealCalls;
  const sealed = agent.sealBlob(data);
  assert(agent.sealCalls === beforeSeal + 1, 'whole blob sealed exactly once');
  const expected = chunkMedia(sealed, { blobId, kind, name, seconds });
  assert(agent.sealCalls === beforeSeal + 1, 'chunking did not increment blob counter');
  const transfer = new MediaTransfer({
    dir: path.join(dir, 'manifests'), blobId, kind, name, seconds, sealed, sourceFile,
    sendAwait: (m) => broker.sendAwait(m), retryDelaysMs: retryDelaysMs || DEFAULT_BACKOFF_MS
  });
  return { transfer, sealed, expected, sourceFile, manifestDir: path.join(dir, 'manifests') };
}

async function verifyArrival({ relayUrl, blobId, expected, sealed, sourceFile }) {
  const arrival = await getStored(relayUrl, blobId);
  assert(arrival, `blob ${blobId} not stored on relay`);
  assert(arrival.sha256 === expected.sha256, 'arrival sha256 mismatch');
  assert(arrival.bytes === sealed.length, 'arrival bytes mismatch');
  assert(arrival.total === expected.total, 'arrival chunk count mismatch');
  assert(!fs.existsSync(sourceFile), 'source file was not deleted after final ack');
  return arrival;
}

function chunkSizes(sealed, total) {
  const out = [];
  for (let seq = 0; seq < total; seq++) out.push(Math.min(MAX_CHUNK_BYTES, sealed.length - seq * MAX_CHUNK_BYTES));
  return out;
}

export async function runMediaAcceptance(opts = {}) {
  const root = opts.workDir || fs.mkdtempSync(path.join(os.tmpdir(), 'sync2-media-acceptance-'));
  const keepWork = Boolean(opts.workDir);
  const target = opts.target || 'mock';
  const agent = new MockAgent();
  const results = [];
  const relayTarget = target === 'real-relay';
  const startRelay = (port = 0, host = '127.0.0.1') => relayTarget ? startRealRelay(port) : startMockRelay(port, host);

  async function runCase(id, title, fn) {
    const started = process.hrtime.bigint();
    try {
      const m = await fn();
      const duration = Number(process.hrtime.bigint() - started) / 1e6;
      results.push({ id, title, status: 'PASS', duration_ms: Number(duration.toFixed(1)),
        chunks: m.chunks ?? '-', retries: m.retries ?? 0, detail: m.detail || '', metrics: m.metrics || {} });
    } catch (e) {
      const duration = Number(process.hrtime.bigint() - started) / 1e6;
      results.push({ id, title, status: 'FAIL', duration_ms: Number(duration.toFixed(1)),
        chunks: '-', retries: '-', detail: e.message, metrics: {} });
    }
  }

  const jpeg200 = () => agent.captureJpeg({ width: 1600, height: 1200, bytes: 200 * 1024 });

  await runCase(1, '200 KB JPEG end-to-end (chunks + sha256 on arrival)', async () => {
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const jpeg = jpeg200();
      const dir = path.join(root, 'case1');
      const u = makeUpload({ agent, broker, dir, blobId: 'case1-jpeg', kind: 'photo', name: 'photo-200k.jpg', seconds: 0, data: jpeg.data });
      const res = await u.transfer.run();
      assert(res.complete, 'transfer did not complete');
      const arrival = await verifyArrival({ relayUrl: r.url, blobId: 'case1-jpeg', expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
      return {
        chunks: u.expected.total, retries: broker.retries,
        detail: `${jpeg.data.length}B 1600x1200 chunks=${u.expected.total} sizes=${chunkSizes(u.sealed, u.expected.total).join('/')} sha=${arrival.sha256.slice(0, 12)}… arrival totals=${arrival.total} sha ok`,
        metrics: { bytes: jpeg.data.length, sealed_bytes: u.sealed.length, chunk_count: u.expected.total,
          chunk_sizes: chunkSizes(u.sealed, u.expected.total), sha256: u.expected.sha256,
          retries: broker.retries, source_deleted: !fs.existsSync(u.sourceFile) }
      };
    } finally { await stopRelay(r); }
  });

  await runCase(2, 'multi-chunk force-killed mid-send, relaunch resumes from manifest', async () => {
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const dir = path.join(root, 'case2');
      const u = makeUpload({ agent, broker, dir, blobId: 'case2-resume', kind: 'file', name: 'resume-1.5m.bin', seconds: 0, data: multiBlob(2) });
      assertMultiChunk(u.sealed, u.expected);
      await u.transfer.prepare();
      await u.transfer.sendSeq(0);
      await u.transfer.sendSeq(1);
      assert(fs.existsSync(u.sourceFile), 'source removed before final ack');
      assert(loadManifests(u.manifestDir).length === 1, 'manifest missing after kill');
      // Simulated force-kill: abandon t1; relaunch creates a new transfer from disk.
      const t2 = new MediaTransfer({
        dir: u.manifestDir, blobId: 'case2-resume', kind: 'file', name: 'resume-1.5m.bin', seconds: 0,
        sealed: null, sourceFile: u.sourceFile, sendAwait: (m) => broker.sendAwait(m), retryDelaysMs: DEFAULT_BACKOFF_MS
      });
      const res = await t2.run();
      assert(res.complete, 'resumed transfer did not complete');
      assert(u.expected.total >= 5 && u.sealed.length >= MIN_SEALED_BYTES, 'resume blob not multi-chunk');
      assert(t2.sentCounts[0] === undefined && t2.sentCounts[1] === undefined, 'resume resent already acked chunks');
      assert(t2.sentCounts[2] === 1, 'resume did not start at next missing chunk');
      const arrival = await verifyArrival({ relayUrl: r.url, blobId: 'case2-resume', expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
      assert(loadManifests(u.manifestDir).length === 0, 'manifest not deleted after final ack');
      return {
        chunks: u.expected.total, retries: broker.retries,
        detail: `sealed=${u.sealed.length}B chunks=${u.expected.total} sizes=${chunkSizes(u.sealed, u.expected.total).join('/')}; killed after acked 0,1; manifest resumed; t2 sent=${JSON.stringify(t2.sentCounts)}; source deleted after final; arrival totals=${arrival.total}`,
        metrics: { bytes: MULTI_BLOB_BYTES, sealed_bytes: u.sealed.length, chunk_count: u.expected.total,
          chunk_sizes: chunkSizes(u.sealed, u.expected.total), resumed_sent: t2.sentCounts,
          manifest_resumed: true, source_deleted: !fs.existsSync(u.sourceFile), retries: broker.retries }
      };
    } finally { await stopRelay(r); }
  });

  await runCase(3, 'middle chunk corrupted in flight, retried, completes', async () => {
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const dir = path.join(root, 'case3');
      const u = makeUpload({ agent, broker, dir, blobId: 'case3-corrupt', kind: 'file', name: 'corrupt-1.5m.bin', data: multiBlob(3) });
      assertMultiChunk(u.sealed, u.expected);
      const mid = middleSeq(u.expected.total);
      broker.faults.corrupt[mid] = 1;
      const res = await u.transfer.run();
      assert(res.complete, 'transfer did not complete after corruption retry');
      assert(broker.corrupted === 1 && broker.corruptSeqs.length === 1 && broker.corruptSeqs[0] === mid, 'corruption not placed on middle chunk');
      assert(broker.retriesBySeq[mid] === 1 && Object.keys(broker.retriesBySeq).length === 1, 'retry was not limited to the middle chunk');
      assert(u.transfer.sentCounts[mid] === 2, `middle chunk ${mid} attempts=${u.transfer.sentCounts[mid]} expected 2`);
      for (let s = 0; s < u.expected.total; s++) if (s !== mid) assert((u.transfer.sentCounts[s] || 0) === 1, `chunk ${s} unexpectedly retried`);
      const arrival = await verifyArrival({ relayUrl: r.url, blobId: 'case3-corrupt', expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
      const health = await getHealth(r.url);
      assert(health.media.corrupt >= 1, 'relay did not count corrupt chunk');
      return {
        chunks: u.expected.total, retries: broker.retries,
        detail: `sealed=${u.sealed.length}B chunks=${u.expected.total}; corrupt middle seq=${mid} (not 0/${u.expected.total - 1}); retried seq=${mid} attempts=${u.transfer.sentCounts[mid]} only; relay corrupt counter=${health.media.corrupt}; sha on arrival ok`,
        metrics: { bytes: MULTI_BLOB_BYTES, sealed_bytes: u.sealed.length, chunk_count: u.expected.total,
          chunk_sizes: chunkSizes(u.sealed, u.expected.total), target_seq: mid, retries: broker.retries,
          retries_by_seq: broker.retriesBySeq, corrupted: broker.corrupted, relay_corrupt_counter: health.media.corrupt,
          attempts: u.transfer.sentCounts, source_deleted: !fs.existsSync(u.sourceFile), arrival }
      };
    } finally { await stopRelay(r); }
  });

  await runCase(4, 'middle chunk dropped in flight, retried, completes', async () => {
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const dir = path.join(root, 'case4');
      const u = makeUpload({ agent, broker, dir, blobId: 'case4-drop', kind: 'file', name: 'drop-1.5m.bin', data: multiBlob(4) });
      assertMultiChunk(u.sealed, u.expected);
      const mid = middleSeq(u.expected.total);
      broker.faults.drop[mid] = 1;
      const res = await u.transfer.run();
      assert(res.complete, 'transfer did not complete after drop retry');
      assert(broker.dropped === 1 && broker.dropSeqs[0] === mid, 'drop not placed on middle chunk');
      assert(broker.retriesBySeq[mid] === 1 && Object.keys(broker.retriesBySeq).length === 1, 'retry was not limited to middle chunk');
      assert(u.transfer.sentCounts[mid] === 2, `middle chunk ${mid} attempts=${u.transfer.sentCounts[mid]} expected 2`);
      for (let s = 0; s < u.expected.total; s++) if (s !== mid) assert((u.transfer.sentCounts[s] || 0) === 1, `chunk ${s} unexpectedly retried`);
      await verifyArrival({ relayUrl: r.url, blobId: 'case4-drop', expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
      return {
        chunks: u.expected.total, retries: broker.retries,
        detail: `sealed=${u.sealed.length}B chunks=${u.expected.total}; drop middle seq=${mid} -> attempts=${u.transfer.sentCounts[mid]}; only seq ${mid} retried; source deleted after final`,
        metrics: { bytes: MULTI_BLOB_BYTES, sealed_bytes: u.sealed.length, chunk_count: u.expected.total,
          chunk_sizes: chunkSizes(u.sealed, u.expected.total), target_seq: mid, retries: broker.retries,
          retries_by_seq: broker.retriesBySeq, dropped: broker.dropped, attempts: u.transfer.sentCounts,
          source_deleted: !fs.existsSync(u.sourceFile) }
      };
    } finally { await stopRelay(r); }
  });

  await runCase(5, 'middle chunk duplicated, reassembly tolerates duplicate, completes', async () => {
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const dir = path.join(root, 'case5');
      const u = makeUpload({ agent, broker, dir, blobId: 'case5-dup', kind: 'file', name: 'dup-1.5m.bin', data: multiBlob(5) });
      assertMultiChunk(u.sealed, u.expected);
      const mid = middleSeq(u.expected.total);
      broker.faults.duplicate[mid] = 1;
      const res = await u.transfer.run();
      assert(res.complete, 'transfer did not complete with duplicate');
      assert(broker.duplicates === 1 && broker.duplicateSeqs[0] === mid, 'duplicate not placed on middle chunk');
      assert(broker.duplicateAcks === 1, 'relay did not acknowledge duplicate idempotently');
      assert(u.transfer.sentCounts[mid] === 1, 'duplicate caused unexpected retry');
      await verifyArrival({ relayUrl: r.url, blobId: 'case5-dup', expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
      const snap = await getStoredBody(r.url);
      const stored = snap.stored.filter(x => x.blobId === 'case5-dup').length;
      assert(stored === 1, 'duplicate stored blob more than once');
      return {
        chunks: u.expected.total, retries: broker.retries,
        detail: `sealed=${u.sealed.length}B chunks=${u.expected.total}; duplicate middle seq=${mid} idempotent acks=${broker.duplicateAcks} stored_once=${stored}; sha on arrival ok`,
        metrics: { bytes: MULTI_BLOB_BYTES, sealed_bytes: u.sealed.length, chunk_count: u.expected.total,
          target_seq: mid, retries: broker.retries, duplicates: broker.duplicates,
          duplicate_seqs: broker.duplicateSeqs, duplicate_acks: broker.duplicateAcks, stored_once: stored,
          source_deleted: !fs.existsSync(u.sourceFile) }
      };
    } finally { await stopRelay(r); }
  });

  await runCase(6, '5 MB blob via external broker (non-loopback host + published packets)', async () => {
    const host = nonLoopbackHost();
    assert(!isLoopbackHost(host.address), `external host ${host.address} is loopback`);
    const external = await startRelay(0, '0.0.0.0');
    const externalUrl = `http://${host.address}:${external.port}`;
    try {
      const broker = new HttpMediaBroker({
        url: externalUrl,
        primaryUrl: 'http://127.0.0.1:1/media', // primary unavailable to force external fallback
        fallbackUrl: `${externalUrl}/media`,
        externalFallback: true
      });
      const blob = Buffer.alloc(5 * 1024 * 1024);
      for (let i = 0; i < blob.length; i++) blob[i] = (i * 13 + 5) & 0xff;
      const dir = path.join(root, 'case6');
      const u = makeUpload({ agent, broker, dir, blobId: 'case6-5mb', kind: 'file', name: 'big.bin', data: blob });
      assertMultiChunk(u.sealed, u.expected);
      const res = await u.transfer.run();
      assert(res.complete, '5 MB transfer did not complete');
      assert(broker.externalFallback === true && broker.fallbackUsed === true, 'external fallback was not used');
      assert(broker.primaryRequests === 0, 'primary endpoint unexpectedly handled requests');
      assert(broker.fallbackRequests >= u.expected.total, `fallback packet count ${broker.fallbackRequests} < ${u.expected.total}`);
      const externalHostname = new URL(broker.fallbackUrl).hostname;
      assert(!isLoopbackHost(externalHostname), `external fallback host ${externalHostname} is loopback`);
      const arrival = await verifyArrival({ relayUrl: externalUrl, blobId: 'case6-5mb', expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
      const snap = await getStoredBody(externalUrl);
      const published = snap.media.requests;
      assert(published === broker.fallbackRequests, `relay published=${published} broker fallback packets=${broker.fallbackRequests}`);
      assert(published >= u.expected.total + 1, `published packets ${published} too low`);
      return {
        chunks: u.expected.total, retries: broker.retries,
        detail: `5MB external_broker=${host.address}:${external.port} non_loopback=true iface=${host.name}; published_packets=${published}; fallback_packets=${broker.fallbackRequests}; chunks=${u.expected.total}; max_chunk=${Math.max(...chunkSizes(u.sealed, u.expected.total))}B; sha on arrival ok`,
        metrics: { bytes: blob.length, sealed_bytes: u.sealed.length, chunk_count: u.expected.total,
          chunk_sizes: chunkSizes(u.sealed, u.expected.total), external_broker_host: host.address,
          external_broker_port: external.port, external_broker_iface: host.name,
          non_loopback: true, primary_requests: broker.primaryRequests,
          fallback_packets: broker.fallbackRequests, published_packets: published,
          fallback_used: broker.fallbackUsed, retries: broker.retries,
          sha256: arrival.sha256 }
      };
    } finally { await stopRelay(external); }
  });

  await runCase(7, 'relay restarted mid-transfer, completes after reconnect', async () => {
    let current = await startRelay();
    try {
      const port = current.port;
      const broker = new HttpMediaBroker({ url: current.url });
      const dir = path.join(root, 'case7');
      const u = makeUpload({ agent, broker, dir, blobId: 'case7-restart', kind: 'file', name: 'restart-1.5m.bin', data: multiBlob(7) });
      assertMultiChunk(u.sealed, u.expected);
      const restartSeq = middleSeq(u.expected.total);
      let restarted = false;
      broker.onAfterAck = async (seq) => {
        if (seq === restartSeq && !restarted) {
          restarted = true;
          await stopRelay(current);
          current = await startRelay(port);
          broker._reconnectDrops = 1;
        }
      };
      const res = await u.transfer.run();
      assert(restarted, 'relay restart did not trigger');
      assert(res.complete, 'transfer did not complete after relay restart');
      assert(broker.networkFailures >= 1, 'no reconnect failure injected');
      assert(broker.retryEvents.some(e => e.reason === 'network' && e.seq === restartSeq + 1), 'network reconnect retry not recorded on next seq');
      const arrival = await verifyArrival({ relayUrl: current.url, blobId: 'case7-restart', expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
      assert(!fs.existsSync(u.sourceFile), 'source file not deleted after final ack');
      return {
        chunks: u.expected.total, retries: broker.retries,
        detail: `sealed=${u.sealed.length}B chunks=${u.expected.total}; restart after middle seq=${restartSeq}; reconnect drop seq=${restartSeq + 1}; retries=${JSON.stringify(broker.retryEvents)}; recovery_resends=${JSON.stringify(u.transfer.sentCounts)}; arrival totals=${arrival.total} sha ok`,
        metrics: { bytes: MULTI_BLOB_BYTES, sealed_bytes: u.sealed.length, chunk_count: u.expected.total,
          restart_after_seq: restartSeq, reconnect_failure_seq: restartSeq + 1,
          retries: broker.retries, retry_events: broker.retryEvents, network_failures: broker.networkFailures,
          recovery_rounds: res.recoveryRounds ?? 0, attempts: u.transfer.sentCounts,
          source_deleted: !fs.existsSync(u.sourceFile), arrival }
      };
    } finally {
      await stopRelay(current);
    }
  });

  await runCase(8, '30 s WAV end-to-end (16 kHz mono, chunks + sha256)', async () => {
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const segments = agent.captureWav(30);
      assert(segments.length === 1, '30 s WAV should be one segment');
      const wav = segments[0].data;
      const parsed = parseWav(wav);
      assert(parsed && parsed.channels === 1 && parsed.sampleRate === 16000 && parsed.bits === 16, 'WAV format cap not 16k mono');
      assert(Math.abs(parsed.seconds - 30) < 0.01, 'WAV duration not 30 s');
      const dir = path.join(root, 'case8');
      const u = makeUpload({ agent, broker, dir, blobId: 'case8-wav30', kind: 'clip', name: 'clip-30s.wav', seconds: 30, data: wav });
      const res = await u.transfer.run();
      assert(res.complete, '30 s WAV transfer did not complete');
      const arrival = await verifyArrival({ relayUrl: r.url, blobId: 'case8-wav30', expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
      return {
        chunks: u.expected.total, retries: broker.retries,
        detail: `WAV 16k mono 30s bytes=${wav.length}; chunks=${u.expected.total} sizes=${chunkSizes(u.sealed, u.expected.total).join('/')}; sha=${arrival.sha256.slice(0, 12)}…; source deleted`,
        metrics: { wav_seconds: 30, sample_rate: parsed.sampleRate, channels: parsed.channels, bits: parsed.bits,
          bytes: wav.length, chunk_count: u.expected.total, chunk_sizes: chunkSizes(u.sealed, u.expected.total),
          retries: broker.retries, source_deleted: !fs.existsSync(u.sourceFile), arrival }
      };
    } finally { await stopRelay(r); }
  });

  await runCase(9, 'capture-side caps: JPEG >1600px downscaled; WAV >60s segmented', async () => {
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const jpegCap = agent.captureJpeg({ width: 4000, height: 3000, bytes: 1_500_000 });
      assert(jpegCap.width <= 1600 && jpegCap.height <= 1600, 'JPEG longest edge not capped at 1600');
      assert(jpegCap.data.length <= 200 * 1024, 'JPEG bytes not capped at 200 KB');
      assert(jpegCap.width === 1600 && jpegCap.height === 1200, 'JPEG expected downscale dimensions');
      const jpegDir = path.join(root, 'case9-jpeg');
      const jup = makeUpload({ agent, broker, dir: jpegDir, blobId: 'case9-jpeg', kind: 'photo', name: 'capped.jpg', data: jpegCap.data });
      const jres = await jup.transfer.run();
      assert(jres.complete, 'capped JPEG transfer failed');
      await verifyArrival({ relayUrl: r.url, blobId: 'case9-jpeg', expected: jup.expected, sealed: jup.sealed, sourceFile: jup.sourceFile });

      const segments = agent.captureWav(75);
      assert(segments.length === 2, '75 s WAV should segment into 2 blobs');
      assert(segments[0].seconds === 60 && segments[1].seconds === 15, 'WAV segmentation must be 60+15 s');
      const wavDir = path.join(root, 'case9-wav');
      const wup = [];
      for (let i = 0; i < segments.length; i++) {
        const p = parseWav(segments[i].data);
        assert(p && p.channels === 1 && p.sampleRate === 16000 && p.bits === 16, 'segment format wrong');
        assert(p.seconds <= 60.001, 'WAV segment exceeds 60 s');
        const u = makeUpload({
          agent, broker, dir: wavDir, blobId: `case9-wav-seg${i}`, kind: 'clip',
          name: `clip-75s-seg${i}.wav`, seconds: segments[i].seconds, data: segments[i].data
        });
        const res2 = await u.transfer.run();
        assert(res2.complete, `WAV segment ${i} transfer failed`);
        await verifyArrival({ relayUrl: r.url, blobId: `case9-wav-seg${i}`, expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
        wup.push({ index: i, seconds: segments[i].seconds, bytes: segments[i].data.length,
          chunks: u.expected.total, chunk_sizes: chunkSizes(u.sealed, u.expected.total) });
      }
      return {
        chunks: jup.expected.total + wup.reduce((a, b) => a + b.chunks, 0), retries: broker.retries,
        detail: `JPEG 4000x3000/1500000B -> ${jpegCap.width}x${jpegCap.height}/${jpegCap.data.length}B before sealing; WAV 75s -> segments=${segments.map(s => s.seconds).join('+')}s each <=60s 16k mono; all uploaded/verified`,
        metrics: { jpeg_original: jpegCap.original, jpeg_capped: { width: jpegCap.width, height: jpegCap.height, bytes: jpegCap.data.length },
          wav_segments: wup, retries: broker.retries, source_deleted: !fs.existsSync(jup.sourceFile) }
      };
    } finally { await stopRelay(r); }
  });

  await runCase(10, 'blob over ceiling fails cleanly and logs counter', async () => {
    const over = agent.attemptOversizeBlob();
    assert(over.ok === false, 'oversize blob was not rejected');
    assert(/ceiling/i.test(over.error || ''), 'oversize error was not clear');
    assert(agent.oversizeCount === 1, 'capture oversize counter did not increment');
    assert(agent.audit.some(l => l.includes('ingest oversize') && l.includes('count=1')), 'capture oversize not logged');
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const msg = {
        type: 'media', action: 'chunk', blobId: 'over-relay', seq: 0, total: 9999,
        sha256: 'x'.repeat(64), chunkSha256: 'x'.repeat(64), kind: 'file', name: 'over.bin', b64: 'AA=='
      };
      const ack = await broker.post(`${r.url}/media`, msg);
      assert(ack.ok === false && ack.reason === 'oversize', 'relay did not reject oversize chunk cleanly');
      const health = await getHealth(r.url);
      assert(health.media.oversize >= 1, 'relay oversize counter did not increment');
      const body = await getStoredBody(r.url);
      assert(body.diag.some(l => l.includes('ingest oversize') && l.includes('count=')), 'relay oversize log missing');
      assert(body.stored.length === 0, 'oversize blob was stored');
      return {
        chunks: 0, retries: 0,
        detail: `capture ceiling ${MAX_BLOB_BYTES}B rejected cleanly (counter=${over.counter}, log ok); relay total=9999 rejected reason=${ack.reason} counter=${health.media.oversize} log ok; nothing stored`,
        metrics: { ceiling_bytes: MAX_BLOB_BYTES, capture_error: over.error, capture_counter: over.counter,
          relay_ack: ack, relay_counter: health.media.oversize, stored_count: body.stored.length }
      };
    } finally { await stopRelay(r); }
  });

  await runCase(11, 'out-of-order delivery (seq 3 before seq 2), reassembly waits then completes', async () => {
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const dir = path.join(root, 'case11');
      fs.mkdirSync(dir, { recursive: true });
      const data = multiBlob(11);
      const sourceFile = path.join(dir, 'ooo-1.5m.bin.src');
      fs.writeFileSync(sourceFile, data);
      const sealed = agent.sealBlob(data);
      const expected = chunkMedia(sealed, { blobId: 'case11-ooo', kind: 'file', name: 'ooo-1.5m.bin' });
      assertMultiChunk(sealed, expected);
      assert(expected.total >= 5, 'out-of-order requires 5+ chunks');
      const order = [0, 1, 3];
      for (let s = 4; s < expected.total; s++) order.push(s);
      order.push(2);
      assert(order.indexOf(3) < order.indexOf(2), 'seq 3 must be delivered before seq 2');
      let waitedAfter3 = false;
      let finalAck = null;
      for (let i = 0; i < order.length; i++) {
        const seq = order[i];
        const ack = await broker.post(`${r.url}/media`, expected.chunks[seq]);
        assert(ack.ok === true, `chunk ${seq} rejected out-of-order: ${JSON.stringify(ack)}`);
        const snap = await getStoredBody(r.url);
        const stored = snap.stored.some(x => x.blobId === 'case11-ooo');
        if (seq === 3) {
          assert(stored === false, 'blob stored before missing seq 2 arrived');
          const sync = await broker.sendAwait({
            type: 'media', action: 'sync', blobId: 'case11-ooo', total: expected.total, sha256: expected.sha256,
            bytes: sealed.length, kind: 'file', name: 'ooo-1.5m.bin', seconds: 0
          });
          assert(sync.ok === true && sync.complete !== true, 'reassembly did not wait incomplete after seq 3');
          assert(sync.have.includes(3) && !sync.have.includes(2), 'sync have-set wrong after seq 3 before 2');
          waitedAfter3 = true;
        }
        if (i === order.length - 1) {
          finalAck = ack;
          assert(ack.complete === true, 'final missing chunk did not complete reassembly');
        } else {
          assert(ack.complete !== true, `unexpected early completion at order step ${i}`);
        }
        assert(fs.existsSync(sourceFile), 'source deleted before final ack in out-of-order case');
      }
      assert(waitedAfter3, 'did not observe wait after seq 3');
      assert(finalAck && finalAck.complete === true, 'final chunk ack not complete');
      assert(fs.existsSync(sourceFile), 'source missing before final release');
      fs.unlinkSync(sourceFile); // release source only after final complete ack
      const arrival = await verifyArrival({ relayUrl: r.url, blobId: 'case11-ooo', expected, sealed, sourceFile });
      return {
        chunks: expected.total, retries: broker.retries,
        detail: `sealed=${sealed.length}B chunks=${expected.total}; delivery order=${order.join(',')} (seq3 before seq2); after seq3 stored=false sync.complete=false have had 3 not 2; seq2 arrived last -> complete; arrival totals=${arrival.total} sha ok`,
        metrics: { bytes: data.length, sealed_bytes: sealed.length, chunk_count: expected.total,
          delivery_order: order, seq3_before_seq2: true, waited_incomplete: true,
          source_deleted: !fs.existsSync(sourceFile), arrival }
      };
    } finally { await stopRelay(r); }
  });

  await runCase(12, 'final chunk corrupted (valid chunkSha) -> whole-blob sha rejects, retry succeeds', async () => {
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const dir = path.join(root, 'case12');
      const u = makeUpload({ agent, broker, dir, blobId: 'case12-finalcorrupt', kind: 'file', name: 'finalcorrupt-1.5m.bin', data: multiBlob(12) });
      assertMultiChunk(u.sealed, u.expected);
      const finalSeq = u.expected.total - 1;
      assert(finalSeq > 0, 'final seq must not be first');
      broker.faults.wholeFinal[finalSeq] = 1;
      const res = await u.transfer.run();
      assert(res.complete, 'transfer did not complete after final chunk whole-hash retry');
      assert(broker.wholeFinalSeqs.length === 1 && broker.wholeFinalSeqs[0] === finalSeq, 'final chunk not targeted');
      assert(broker.hashMismatchCount === 1 && broker.hashMismatchReason === 'hashMismatch', 'whole-blob hashMismatch not observed');
      assert(broker.storedAtHashMismatch === 0, 'blob was stored despite whole-blob hash mismatch');
      assert(broker.retriesBySeq[finalSeq] === 1 && Object.keys(broker.retriesBySeq).length === 1, 'only final chunk should retry after hashMismatch');
      assert(u.transfer.sentCounts[finalSeq] === 2, `final chunk attempts=${u.transfer.sentCounts[finalSeq]} expected 2`);
      const arrival = await verifyArrival({ relayUrl: r.url, blobId: 'case12-finalcorrupt', expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
      assert(arrival.sha256 === u.expected.sha256, 'stored sha is not original whole-blob sha256');
      const snap = await getStoredBody(r.url);
      const stored = snap.stored.filter(x => x.blobId === 'case12-finalcorrupt').length;
      assert(stored === 1, 'stored blob count not 1 after retry');
      const health = await getHealth(r.url);
      assert(health.media.corrupt >= 1, 'relay corrupt counter not incremented for hashMismatch');
      return {
        chunks: u.expected.total, retries: broker.retries,
        detail: `sealed=${u.sealed.length}B chunks=${u.expected.total}; final seq=${finalSeq} corrupted with matching chunkSha; relay hashMismatch stored=${broker.storedAtHashMismatch}; retried final attempts=${u.transfer.sentCounts[finalSeq]}; arrival sha=${arrival.sha256.slice(0, 12)}… matches original; stored once`,
        metrics: { bytes: MULTI_BLOB_BYTES, sealed_bytes: u.sealed.length, chunk_count: u.expected.total,
          final_seq: finalSeq, whole_hash_mismatch_count: broker.hashMismatchCount,
          hash_mismatch_reason: broker.hashMismatchReason, stored_at_hash_mismatch: broker.storedAtHashMismatch,
          retries: broker.retries, retries_by_seq: broker.retriesBySeq, attempts: u.transfer.sentCounts,
          relay_corrupt_counter: health.media.corrupt, stored_once: stored,
          source_deleted: !fs.existsSync(u.sourceFile), arrival }
      };
    } finally { await stopRelay(r); }
  });

  await runCase(13, 'permanently failing chunk exhausts 5 attempts; manifest/source released', async () => {
    const r = await startRelay();
    try {
      const broker = new HttpMediaBroker({ url: r.url });
      const dir = path.join(root, 'case13');
      const u = makeUpload({ agent, broker, dir, blobId: 'case13-permfail', kind: 'file', name: 'permfail-1.5m.bin', data: multiBlob(13) });
      assertMultiChunk(u.sealed, u.expected);
      const mid = middleSeq(u.expected.total);
      broker.faults.drop[mid] = 99;
      let error = null;
      try { await u.transfer.run(); } catch (e) { error = e; }
      assert(error, 'permanently failing transfer did not fail');
      assert(/failed after 5 attempts/.test(error.message), `unexpected failure message: ${error.message}`);
      assert(u.transfer.sentCounts[mid] === 5, `attempts=${u.transfer.sentCounts[mid]} expected 5`);
      assert(broker.dropSeqs.filter(s => s === mid).length === 5, 'drops not all on middle seq');
      assert(loadManifests(u.manifestDir).length === 0, 'manifest leaked after permanent failure');
      assert(!fs.existsSync(u.sourceFile), 'source file leaked after permanent failure');
      assert(!fs.existsSync(path.join(u.manifestDir, 'case13-permfail.sealed')), 'sealed file leaked after permanent failure');
      const stored = (await getStoredBody(r.url)).stored.filter(x => x.blobId === 'case13-permfail').length;
      assert(stored === 0, 'permanently failing blob was stored');
      return {
        chunks: u.expected.total, retries: broker.retries,
        detail: `sealed=${u.sealed.length}B chunks=${u.expected.total}; middle seq=${mid} dropped permanently; attempts=${u.transfer.sentCounts[mid]}/5; manifest_remaining=0 source_exists=false sealed_exists=false stored=0; clean permanent failure`,
        metrics: { bytes: MULTI_BLOB_BYTES, sealed_bytes: u.sealed.length, chunk_count: u.expected.total,
          target_seq: mid, attempts: u.transfer.sentCounts, retries: broker.retries,
          dropped_attempts: broker.dropSeqs.filter(s => s === mid).length,
          manifest_remaining: loadManifests(u.manifestDir).length,
          source_exists: fs.existsSync(u.sourceFile),
          sealed_exists: fs.existsSync(path.join(u.manifestDir, 'case13-permfail.sealed')),
          stored_count: stored, error: error.message }
      };
    } finally { await stopRelay(r); }
  });

  const invariantOk = agent.counterInvariant();
  if (!invariantOk) {
    const last = results[results.length - 1];
    last.status = 'FAIL';
    last.detail = 'blob counter invariant violated: counter must increment once per blob, never per chunk';
  }
  const passed = results.filter(x => x.status === 'PASS').length;
  const summary = {
    target,
    cases: results,
    passed,
    failed: results.length - passed,
    total: results.length,
    seal_calls: agent.sealCalls,
    blob_counters: agent.blobCounters,
    blob_counter_invariant: invariantOk,
    oversize_count: agent.oversizeCount,
    duration_ms: Number(Number(process.hrtime.bigint() - startedSuite) / 1e6).toFixed(1)
  };
  if (!keepWork) { try { fs.rmSync(root, { recursive: true, force: true }); } catch {} }
  return summary;
}

const startedSuite = process.hrtime.bigint();

export function formatSummary(summary) {
  const lines = [];
  lines.push(`target: ${summary.target || 'mock'}`);
  lines.push('id  status  chunks  retries  duration_ms  case');
  lines.push('--  ------  ------  -------  -----------  ----');
  for (const r of summary.cases) {
    lines.push(`${String(r.id).padEnd(2)}  ${r.status.padEnd(6)}  ${String(r.chunks).padEnd(6)}  ${String(r.retries).padEnd(7)}  ${String(r.duration_ms).padEnd(11)}  ${r.title}`);
    lines.push(`    ${r.detail}`);
  }
  lines.push(`SUMMARY: ${summary.passed}/${summary.total} passed, ${summary.failed} failed; blob_seals=${summary.seal_calls} counters=${summary.blob_counters.join(',')} invariant=${summary.blob_counter_invariant}`);
  return lines.join('\n');
}

if (process.argv[1] === fileURLToPath(import.meta.url)) {
  const i = process.argv.indexOf('--serve');
  if (i >= 0) {
    const port = Number(process.argv[i + 1] || 0);
    const server = http.createServer((req, res) => {
      if (req.method === 'GET' && req.url === '/health') {
        res.writeHead(200, { 'Content-Type': 'application/json' });
        res.end(JSON.stringify({ ok: true, agent: 'mock-agent' }));
        return;
      }
      if (req.method === 'POST' && req.url === '/run') {
        runMediaAcceptance({ target: 'mock' }).then(summary => {
          res.writeHead(200, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify(summary));
        }).catch(err => {
          res.writeHead(500, { 'Content-Type': 'application/json' });
          res.end(JSON.stringify({ error: String(err && err.message || err) }));
        });
        return;
      }
      res.writeHead(404, { 'Content-Type': 'application/json' });
      res.end(JSON.stringify({ error: 'not found' }));
    });
    server.listen(port, '127.0.0.1', () => {
      process.stdout.write(`mock-agent listening ${server.address().port}\n`);
    });
    const stop = () => server.close(() => process.exit(0));
    process.on('SIGTERM', stop);
    process.on('SIGINT', stop);
  } else {
    runMediaAcceptance({ target: 'mock' }).then(summary => {
      process.stdout.write(formatSummary(summary) + '\n');
      process.exit(summary.failed ? 1 : 0);
    }).catch(err => {
      process.stderr.write(`mock-agent error: ${err && err.stack || err}\n`);
      process.exit(1);
    });
  }
}
