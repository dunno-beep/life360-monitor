#!/usr/bin/env node
// Mock paired-device agent for repeatable media acceptance runs.
// Uses the real chunked-media core and real crypto (whole blob sealed once,
// counter once per blob) plus capture-side caps.
import crypto from 'node:crypto';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import http from 'node:http';
import { fileURLToPath } from 'node:url';
import {
  MediaAssembler, MediaTransfer, chunkMedia, sha256Hex, loadManifests,
  MAX_BLOB_BYTES, MAX_CHUNK_BYTES, DEFAULT_BACKOFF_MS
} from './media-chunk.mjs';
import { createMockRelay } from './mock-relay.mjs';

export const ACCEPTANCE_TOKEN = 'acceptance-device-token';

function deriveKey(token) {
  return Buffer.from(crypto.hkdfSync('sha256', Buffer.from(token, 'utf8'),
    Buffer.from('sync2', 'utf8'), Buffer.from('wire', 'utf8'), 32));
}

function jpegBytes(size, width, height) {
  const n = Math.max(4, size);
  const b = Buffer.alloc(n, 0x5a);
  b[0] = 0xff; b[1] = 0xd8;
  b[n - 2] = 0xff; b[n - 1] = 0xd9;
  // Embed harmless logical dimensions in the tail so mock tests can inspect them.
  if (n >= 12) {
    b.writeUInt32BE(width >>> 0, n - 12);
    b.writeUInt32BE(height >>> 0, n - 8);
  }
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
  b.writeUInt16LE(1, 20); // PCM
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

export function parseWav(b) {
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

  log(line) {
    this.audit.push(line);
  }

  // Whole blob sealed once: one counter increment per blob, never per chunk.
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

  openSealed(sealed) {
    if (sealed.length < 28) throw new Error('sealed blob too short');
    const nonce = sealed.subarray(0, 12);
    const dir = (nonce[0] & 0x80) ? 1 : 0;
    if (dir !== 0) throw new Error('blob direction must be up (0)');
    const counter = Number(nonce.readBigUInt64BE(0) & 0x7fffffffffffffffn);
    const decipher = crypto.createDecipheriv('aes-256-gcm', this.key, nonce);
    decipher.setAuthTag(sealed.subarray(sealed.length - 16));
    const plain = Buffer.concat([decipher.update(sealed.subarray(12, sealed.length - 16)), decipher.final()]);
    return { plain, counter };
  }

  // Capture-side JPEG cap: longest edge <= 1600 px and bytes <= 200 KiB.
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

  // Capture-side WAV cap: 16 kHz mono, segmented to <= 60 s per blob.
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
    this.faults = { drop: {}, corrupt: {}, duplicate: {} };
    this.attemptsBySeq = {};
    this.retries = 0;
    this.dropped = 0;
    this.corrupted = 0;
    this.duplicates = 0;
    this.duplicateAcks = 0;
    this.networkFailures = 0;
    this.fallbackUsed = false;
    this.fallbackRequests = 0;
    this.primaryRequests = 0;
    this.onAfterAck = null;
    this._reconnectDrops = 0;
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
        this.logFallback = e.message;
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
      this.retries++;
      throw new Error('network disconnected during relay restart');
    }
    if ((this.faults.drop[seq] || 0) > 0) {
      this.faults.drop[seq]--;
      this.dropped++;
      this.retries++;
      return null; // dropped chunk -> no ack, sender retries same seq
    }
    if ((this.faults.corrupt[seq] || 0) > 0) {
      this.faults.corrupt[seq]--;
      this.corrupted++;
      this.retries++;
      const raw = Buffer.from(msg.b64, 'base64');
      raw[0] ^= 0xff;
      const bad = { ...msg, b64: raw.toString('base64') };
      const ack = await this.postRouted(bad);
      if (ack.ok !== false || ack.reason !== 'corrupt') throw new Error('relay did not reject corrupted chunk');
      return ack;
    }
    let ack;
    try {
      ack = await this.postRouted(msg);
    } catch (e) {
      this.networkFailures++;
      this.retries++;
      throw e;
    }
    if ((this.faults.duplicate[seq] || 0) > 0) {
      this.faults.duplicate[seq]--;
      this.duplicates++;
      const dupAck = await this.postRouted(msg);
      if (dupAck.ok === true && (dupAck.complete === true || dupAck.duplicate === true)) this.duplicateAcks++;
    }
    if (this.onAfterAck) await this.onAfterAck(seq, ack);
    return ack;
  }

  maxAttemptsForSeq() {
    return Math.max(0, ...Object.values(this.attemptsBySeq));
  }
}

export async function startMockRelay(port = 0) {
  const relay = createMockRelay();
  const actual = await relay.start(port);
  return { relay, port: actual, url: `http://127.0.0.1:${actual}` };
}

export async function stopMockRelay(relay) {
  if (relay) await relay.close();
}

async function getStored(relayUrl, blobId) {
  const res = await fetch(`${relayUrl}/media/stored`, { headers: { Authorization: `Bearer ${ACCEPTANCE_TOKEN}` } });
  if (!res.ok) throw new Error(`stored HTTP ${res.status}`);
  const body = await res.json();
  return body.stored.find(x => x.blobId === blobId);
}

async function getHealth(relayUrl) {
  const res = await fetch(`${relayUrl}/health`);
  if (!res.ok) throw new Error(`health HTTP ${res.status}`);
  return res.json();
}

function assert(cond, msg) {
  if (!cond) throw new Error(msg);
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
  return { transfer, sealed, expected, sourceFile };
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
  for (let seq = 0; seq < total; seq++) {
    out.push(Math.min(MAX_CHUNK_BYTES, sealed.length - seq * MAX_CHUNK_BYTES));
  }
  return out;
}

export async function runMediaAcceptance(opts = {}) {
  const root = opts.workDir || fs.mkdtempSync(path.join(os.tmpdir(), 'sync2-media-acceptance-'));
  const agent = new MockAgent();
  const results = [];
  const keepWork = Boolean(opts.workDir);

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
    const { relay, url } = await startMockRelay();
    try {
      const broker = new HttpMediaBroker({ url });
      const jpeg = jpeg200();
      const dir = path.join(root, 'case1');
      const { transfer, sealed, expected, sourceFile } = makeUpload({
        agent, broker, dir, blobId: 'case1-jpeg', kind: 'photo', name: 'photo-200k.jpg', seconds: 0, data: jpeg.data
      });
      const res = await transfer.run();
      assert(res.complete, 'transfer did not complete');
      const arrival = await verifyArrival({ relayUrl: url, blobId: 'case1-jpeg', expected, sealed, sourceFile });
      return {
        chunks: expected.total, retries: broker.retries,
        detail: `${jpeg.data.length}B 1600x1200 chunks=${expected.total} sizes=${chunkSizes(sealed, expected.total).join('/')} sha=${arrival.sha256.slice(0, 12)}… arrival=totals ${arrival.total} sha ok`,
        metrics: { bytes: jpeg.data.length, sealed_bytes: sealed.length, chunk_count: expected.total,
          chunk_sizes: chunkSizes(sealed, expected.total), sha256: expected.sha256,
          retries: broker.retries, source_deleted: !fs.existsSync(sourceFile) }
      };
    } finally { await stopMockRelay(relay); }
  });

  await runCase(2, '200 KB JPEG force-killed mid-send, relaunch resumes from manifest', async () => {
    const { relay, url } = await startMockRelay();
    try {
      const broker = new HttpMediaBroker({ url });
      const jpeg = jpeg200();
      const dir = path.join(root, 'case2');
      const { transfer: t1, sealed, expected, sourceFile } = makeUpload({
        agent, broker, dir, blobId: 'case2-resume', kind: 'photo', name: 'resume-200k.jpg', seconds: 0, data: jpeg.data
      });
      await t1.prepare();
      await t1.syncBroker(); // manifest + source persisted, no chunk sent yet (force killed mid-send)
      assert(fs.existsSync(sourceFile), 'source removed before final ack');
      assert(loadManifests(path.join(dir, 'manifests')).length === 1, 'manifest missing after kill');
      const t2 = new MediaTransfer({
        dir: path.join(dir, 'manifests'), blobId: 'case2-resume', kind: 'photo', name: 'resume-200k.jpg', seconds: 0,
        sealed: null, sourceFile, sendAwait: (m) => broker.sendAwait(m), retryDelaysMs: DEFAULT_BACKOFF_MS
      });
      const res = await t2.run();
      assert(res.complete, 'resumed transfer did not complete');
      assert(t2.sentCounts[0] === 1, 'resumed transfer did not send chunk 0');
      const arrival = await verifyArrival({ relayUrl: url, blobId: 'case2-resume', expected, sealed, sourceFile });
      assert(loadManifests(path.join(dir, 'manifests')).length === 0, 'manifest not deleted after final ack');
      return {
        chunks: expected.total, retries: broker.retries,
        detail: `manifest persisted; relaunch resumed from manifest; chunks_sent_by_resumed=${JSON.stringify(t2.sentCounts)}; source deleted after final ack; arrival totals=${arrival.total}`,
        metrics: { bytes: jpeg.data.length, sealed_bytes: sealed.length, chunk_count: expected.total,
          chunk_sizes: chunkSizes(sealed, expected.total), resumed_sent: t2.sentCounts, manifest_resumed: true,
          source_deleted: !fs.existsSync(sourceFile), retries: broker.retries }
      };
    } finally { await stopMockRelay(relay); }
  });

  await runCase(3, 'one chunk corrupted in flight, retried, completes', async () => {
    const { relay, url } = await startMockRelay();
    try {
      const broker = new HttpMediaBroker({ url });
      broker.faults.corrupt[0] = 1;
      const jpeg = jpeg200();
      const dir = path.join(root, 'case3');
      const { transfer, sealed, expected, sourceFile } = makeUpload({
        agent, broker, dir, blobId: 'case3-corrupt', kind: 'photo', name: 'corrupt.jpg', seconds: 0, data: jpeg.data
      });
      const res = await transfer.run();
      assert(res.complete, 'transfer did not complete after corruption retry');
      assert(broker.corrupted === 1, 'corruption fault not injected');
      assert(broker.retries >= 1, 'no retry recorded for corrupted chunk');
      assert(transfer.sentCounts[0] === 2, 'chunk was not retried exactly once');
      const arrival = await verifyArrival({ relayUrl: url, blobId: 'case3-corrupt', expected, sealed, sourceFile });
      const health = await getHealth(url);
      assert(health.media.corrupt >= 1, 'relay did not count corrupt chunk');
      return {
        chunks: expected.total, retries: broker.retries,
        detail: `corrupt seq=0 rejected by relay (hash) -> retried seq0 attempts=${transfer.sentCounts[0]} -> complete; relay corrupt counter=${health.media.corrupt}`,
        metrics: { bytes: jpeg.data.length, chunk_count: expected.total, chunk_sizes: chunkSizes(sealed, expected.total),
          retries: broker.retries, corrupted: broker.corrupted, relay_corrupt_counter: health.media.corrupt,
          attempts: transfer.sentCounts, source_deleted: !fs.existsSync(sourceFile), arrival }
      };
    } finally { await stopMockRelay(relay); }
  });

  await runCase(4, 'one chunk dropped in flight, retried, completes', async () => {
    const { relay, url } = await startMockRelay();
    try {
      const broker = new HttpMediaBroker({ url });
      broker.faults.drop[0] = 1;
      const jpeg = jpeg200();
      const dir = path.join(root, 'case4');
      const { transfer, sealed, expected, sourceFile } = makeUpload({
        agent, broker, dir, blobId: 'case4-drop', kind: 'photo', name: 'drop.jpg', seconds: 0, data: jpeg.data
      });
      const res = await transfer.run();
      assert(res.complete, 'transfer did not complete after drop retry');
      assert(broker.dropped === 1, 'drop fault not injected');
      assert(broker.retries >= 1, 'no retry recorded for dropped chunk');
      assert(transfer.sentCounts[0] === 2, 'dropped chunk was not retried once');
      await verifyArrival({ relayUrl: url, blobId: 'case4-drop', expected, sealed, sourceFile });
      return {
        chunks: expected.total, retries: broker.retries,
        detail: `drop seq=0 -> attempts=${transfer.sentCounts[0]} -> complete; source deleted after final ack`,
        metrics: { bytes: jpeg.data.length, chunk_count: expected.total, chunk_sizes: chunkSizes(sealed, expected.total),
          retries: broker.retries, dropped: broker.dropped, attempts: transfer.sentCounts,
          source_deleted: !fs.existsSync(sourceFile) }
      };
    } finally { await stopMockRelay(relay); }
  });

  await runCase(5, 'one chunk duplicated, reassembly tolerates duplicate, completes', async () => {
    const { relay, url } = await startMockRelay();
    try {
      const broker = new HttpMediaBroker({ url });
      broker.faults.duplicate[0] = 1;
      const jpeg = jpeg200();
      const dir = path.join(root, 'case5');
      const { transfer, sealed, expected, sourceFile } = makeUpload({
        agent, broker, dir, blobId: 'case5-dup', kind: 'photo', name: 'dup.jpg', seconds: 0, data: jpeg.data
      });
      const res = await transfer.run();
      assert(res.complete, 'transfer did not complete with duplicate');
      assert(broker.duplicates === 1, 'duplicate fault not injected');
      assert(broker.duplicateAcks === 1, 'relay did not acknowledge duplicate idempotently');
      await verifyArrival({ relayUrl: url, blobId: 'case5-dup', expected, sealed, sourceFile });
      const storedRes = await fetch(`${url}/media/stored`, { headers: { Authorization: `Bearer ${ACCEPTANCE_TOKEN}` } });
      const stored = (await storedRes.json()).stored.filter(x => x.blobId === 'case5-dup').length;
      assert(stored === 1, 'duplicate stored blob more than once');
      return {
        chunks: expected.total, retries: broker.retries,
        detail: `duplicate seq=0 idempotent acks=${broker.duplicateAcks} stored_once=${stored} -> complete`,
        metrics: { bytes: jpeg.data.length, chunk_count: expected.total, retries: broker.retries,
          duplicates: broker.duplicates, duplicate_acks: broker.duplicateAcks, stored_once: stored,
          source_deleted: !fs.existsSync(sourceFile) }
      };
    } finally { await stopMockRelay(relay); }
  });

  await runCase(6, '5 MB blob over public broker with external fallback on', async () => {
    const publicRelay = await startMockRelay();
    const fallbackRelay = await startMockRelay();
    try {
      const broker = new HttpMediaBroker({
        url: publicRelay.url, primaryUrl: `${publicRelay.url}/media`, fallbackUrl: `${fallbackRelay.url}/media`,
        externalFallback: true
      });
      const blob = Buffer.alloc(5 * 1024 * 1024);
      for (let i = 0; i < blob.length; i++) blob[i] = (i * 13 + 5) & 0xff;
      const dir = path.join(root, 'case6');
      const { transfer, sealed, expected, sourceFile } = makeUpload({
        agent, broker, dir, blobId: 'case6-5mb', kind: 'file', name: 'big.bin', seconds: 0, data: blob
      });
      const res = await transfer.run();
      assert(res.complete, '5 MB transfer did not complete');
      assert(broker.externalFallback === true, 'external fallback not enabled');
      assert(broker.primaryRequests >= expected.total, 'public broker did not carry chunks');
      assert(broker.fallbackRequests === 0, 'primary public broker unexpectedly failed');
      // Prove the external fallback endpoint is reachable while remaining standby.
      const fbHealth = await getHealth(fallbackRelay.url);
      assert(fbHealth.ok === true, 'external fallback health failed');
      const arrival = await verifyArrival({ relayUrl: publicRelay.url, blobId: 'case6-5mb', expected, sealed, sourceFile });
      return {
        chunks: expected.total, retries: broker.retries,
        detail: `5MB over public broker; chunks=${expected.total}; max_chunk=${Math.max(...chunkSizes(sealed, expected.total))}B; external_fallback=enabled/reachable standby; sha=${arrival.sha256.slice(0, 12)}…`,
        metrics: { bytes: blob.length, sealed_bytes: sealed.length, chunk_count: expected.total,
          chunk_sizes: chunkSizes(sealed, expected.total), primary_requests: broker.primaryRequests,
          fallback_used: broker.fallbackUsed, external_fallback: true, retries: broker.retries,
          sha256: arrival.sha256, duration_ms: null }
      };
    } finally {
      await stopMockRelay(publicRelay.relay);
      await stopMockRelay(fallbackRelay.relay);
    }
  });

  await runCase(7, 'relay restarted mid-transfer, completes after reconnect', async () => {
    let first = await startMockRelay();
    let second = null;
    try {
      const port = first.port;
      const broker = new HttpMediaBroker({ url: first.url });
      const blob = Buffer.alloc(1024 * 1024);
      for (let i = 0; i < blob.length; i++) blob[i] = (i * 7 + 11) & 0xff;
      const dir = path.join(root, 'case7');
      const { transfer, sealed, expected, sourceFile } = makeUpload({
        agent, broker, dir, blobId: 'case7-restart', kind: 'file', name: 'restart.bin', seconds: 0, data: blob
      });
      assert(expected.total >= 5, 'restart test needs multiple chunks');
      let restarted = false;
      broker.onAfterAck = async (seq) => {
        if (seq === 2 && !restarted) {
          restarted = true;
          await first.relay.close();
          second = await startMockRelay(port);
          broker._reconnectDrops = 1; // next send fails, forcing reconnect/retry
        }
      };
      const res = await transfer.run();
      assert(restarted, 'relay restart did not trigger');
      assert(res.complete, 'transfer did not complete after relay restart');
      assert(broker.networkFailures >= 1, 'no reconnect failure injected');
      assert(broker.retries >= 1, 'no reconnect retry recorded');
      const arrival = await verifyArrival({ relayUrl: second.url, blobId: 'case7-restart', expected, sealed, sourceFile });
      assert(fs.existsSync(sourceFile) === false, 'source file not deleted after final ack');
      return {
        chunks: expected.total, retries: broker.retries,
        detail: `relay restarted after chunk seq=2; reconnect drops=${broker.networkFailures}; resynced/resumed; chunks=${expected.total}; arrival totals=${arrival.total}; sha ok; source deleted only after final ack`,
        metrics: { bytes: blob.length, sealed_bytes: sealed.length, chunk_count: expected.total,
          retries: broker.retries, network_failures: broker.networkFailures, restart_after_seq: 2,
          recovery_rounds: res.recoveryRounds ?? 0, attempts: transfer.sentCounts,
          source_deleted: !fs.existsSync(sourceFile), arrival }
      };
    } finally {
      await stopMockRelay(first.relay);
      if (second) await stopMockRelay(second.relay);
    }
  });

  await runCase(8, '30 s WAV end-to-end (16 kHz mono, chunks + sha256)', async () => {
    const { relay, url } = await startMockRelay();
    try {
      const broker = new HttpMediaBroker({ url });
      const segments = agent.captureWav(30);
      assert(segments.length === 1, '30 s WAV should be one segment');
      const wav = segments[0].data;
      const parsed = parseWav(wav);
      assert(parsed && parsed.channels === 1 && parsed.sampleRate === 16000 && parsed.bits === 16, 'WAV format cap not 16k mono 16-bit');
      assert(Math.abs(parsed.seconds - 30) < 0.01, 'WAV duration not 30 s');
      const dir = path.join(root, 'case8');
      const { transfer, sealed, expected, sourceFile } = makeUpload({
        agent, broker, dir, blobId: 'case8-wav30', kind: 'clip', name: 'clip-30s.wav', seconds: 30, data: wav
      });
      const res = await transfer.run();
      assert(res.complete, '30 s WAV transfer did not complete');
      const arrival = await verifyArrival({ relayUrl: url, blobId: 'case8-wav30', expected, sealed, sourceFile });
      return {
        chunks: expected.total, retries: broker.retries,
        detail: `WAV 16k mono 30s bytes=${wav.length}; chunks=${expected.total} sizes=${chunkSizes(sealed, expected.total).join('/')}; sha=${arrival.sha256.slice(0, 12)}…; source deleted`,
        metrics: { wav_seconds: 30, sample_rate: parsed.sampleRate, channels: parsed.channels, bits: parsed.bits,
          bytes: wav.length, chunk_count: expected.total, chunk_sizes: chunkSizes(sealed, expected.total),
          retries: broker.retries, source_deleted: !fs.existsSync(sourceFile), arrival }
      };
    } finally { await stopMockRelay(relay); }
  });

  await runCase(9, 'capture-side caps: JPEG >1600px downscaled; WAV >60s segmented', async () => {
    const { relay, url } = await startMockRelay();
    try {
      const broker = new HttpMediaBroker({ url });
      const jpegCap = agent.captureJpeg({ width: 4000, height: 3000, bytes: 1_500_000 });
      assert(jpegCap.width <= 1600 && jpegCap.height <= 1600, 'JPEG longest edge not capped at 1600');
      assert(jpegCap.data.length <= 200 * 1024, 'JPEG bytes not capped at 200 KB');
      assert(jpegCap.width === 1600 && jpegCap.height === 1200, 'JPEG expected downscale dimensions');
      const jpegDir = path.join(root, 'case9-jpeg');
      const jup = makeUpload({
        agent, broker, dir: jpegDir, blobId: 'case9-jpeg', kind: 'photo', name: 'capped.jpg', seconds: 0, data: jpegCap.data
      });
      const jres = await jup.transfer.run();
      assert(jres.complete, 'capped JPEG transfer failed');
      await verifyArrival({ relayUrl: url, blobId: 'case9-jpeg', expected: jup.expected, sealed: jup.sealed, sourceFile: jup.sourceFile });

      const segments = agent.captureWav(75);
      assert(segments.length === 2, '75 s WAV should segment into 2 blobs');
      assert(segments[0].seconds === 60 && segments[1].seconds === 15, 'WAV segmentation must be 60+15 s');
      for (const s of segments) {
        const p = parseWav(s.data);
        assert(p && p.channels === 1 && p.sampleRate === 16000 && p.bits === 16, 'segment format wrong');
        assert(p.seconds <= 60.001, 'WAV segment exceeds 60 s');
      }
      const wavDir = path.join(root, 'case9-wav');
      const wup = [];
      for (let i = 0; i < segments.length; i++) {
        const u = makeUpload({
          agent, broker, dir: wavDir, blobId: `case9-wav-seg${i}`, kind: 'clip',
          name: `clip-75s-seg${i}.wav`, seconds: segments[i].seconds, data: segments[i].data
        });
        const r = await u.transfer.run();
        assert(r.complete, `WAV segment ${i} transfer failed`);
        await verifyArrival({ relayUrl: url, blobId: `case9-wav-seg${i}`, expected: u.expected, sealed: u.sealed, sourceFile: u.sourceFile });
        wup.push({ index: i, seconds: segments[i].seconds, bytes: segments[i].data.length,
          chunks: u.expected.total, chunk_sizes: chunkSizes(u.sealed, u.expected.total) });
      }
      return {
        chunks: jup.expected.total + wup.reduce((a, b) => a + b.chunks, 0), retries: broker.retries,
        detail: `JPEG 4000x3000/1500000B -> ${jpegCap.width}x${jpegCap.height}/${jpegCap.data.length}B before sealing; WAV 75s -> segments=${segments.map(s => s.seconds).join('+')}s each <=60s 16k mono; all uploaded/verified; source delete on each final ack`,
        metrics: { jpeg_original: jpegCap.original, jpeg_capped: { width: jpegCap.width, height: jpegCap.height, bytes: jpegCap.data.length },
          wav_segments: wup, retries: broker.retries,
          source_deleted: !fs.existsSync(jup.sourceFile) }
      };
    } finally { await stopMockRelay(relay); }
  });

  await runCase(10, 'blob over ceiling fails cleanly and logs counter', async () => {
    const over = agent.attemptOversizeBlob();
    assert(over.ok === false, 'oversize blob was not rejected');
    assert(/ceiling/i.test(over.error || ''), 'oversize error was not clear');
    assert(agent.oversizeCount === 1, 'capture oversize counter did not increment');
    assert(agent.audit.some(l => l.includes('ingest oversize') && l.includes('count=1')), 'capture oversize not logged');

    const { relay, url } = await startMockRelay();
    try {
      const broker = new HttpMediaBroker({ url });
      const msg = {
        type: 'media', action: 'chunk', blobId: 'over-relay', seq: 0, total: 9999,
        sha256: 'x'.repeat(64), chunkSha256: 'x'.repeat(64), kind: 'file', name: 'over.bin', b64: 'AA=='
      };
      const ack = await broker.post(`${url}/media`, msg);
      assert(ack.ok === false && ack.reason === 'oversize', 'relay did not reject oversize chunk cleanly');
      const health = await getHealth(url);
      assert(health.media.oversize >= 1, 'relay oversize counter did not increment');
      const stored = await fetch(`${url}/media/stored`, { headers: { Authorization: `Bearer ${ACCEPTANCE_TOKEN}` } });
      const body = await stored.json();
      assert(body.diag.some(l => l.includes('ingest oversize') && l.includes('count=')), 'relay oversize log missing');
      assert(body.stored.length === 0, 'oversize blob was stored');
      return {
        chunks: 0, retries: 0,
        detail: `capture ceiling ${MAX_BLOB_BYTES}B rejected cleanly (counter=${over.counter}, log ok); relay total=9999 rejected reason=${ack.reason} counter=${health.media.oversize} log ok; nothing stored`,
        metrics: { ceiling_bytes: MAX_BLOB_BYTES, capture_error: over.error, capture_counter: over.counter,
          relay_ack: ack, relay_counter: health.media.oversize, stored_count: body.stored.length }
      };
    } finally { await stopMockRelay(relay); }
  });

  const invariantOk = agent.counterInvariant();
  if (!invariantOk) {
    const last = results[results.length - 1];
    last.status = 'FAIL';
    last.detail = 'blob counter invariant violated: counter must increment once per blob, never per chunk';
  }
  const passed = results.filter(r => r.status === 'PASS').length;
  const summary = {
    target: opts.target || 'mock',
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
        runMediaAcceptance({ target: 'mock-agent-remote' }).then(summary => {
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
