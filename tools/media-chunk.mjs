#!/usr/bin/env node
// Chunked media protocol core: seal whole blob once, split ciphertext <=256 KiB,
// per-chunk ack/retry, whole-blob hash verification, resumable manifest.
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';

export const MAX_CHUNK_BYTES = 256 * 1024;
export const MAX_BLOB_CHUNKS = 256; // 64 MiB raised ingest ceiling
export const MAX_BLOB_BYTES = MAX_CHUNK_BYTES * MAX_BLOB_CHUNKS;
export const DEFAULT_MAX_ATTEMPTS = 5;
export const DEFAULT_BACKOFF_MS = [100, 200, 400, 800, 1600];

export function sha256Hex(buf) {
  return crypto.createHash('sha256').update(buf).digest('hex');
}

export function chunkMedia(sealed, meta) {
  if (!Buffer.isBuffer(sealed) || sealed.length === 0) throw new Error('sealed blob required');
  if (sealed.length > MAX_BLOB_BYTES) throw new Error('blob exceeds ingest ceiling');
  const sha256 = sha256Hex(sealed);
  const total = Math.ceil(sealed.length / MAX_CHUNK_BYTES);
  const out = [];
  for (let seq = 0; seq < total; seq++) {
    const chunk = sealed.subarray(seq * MAX_CHUNK_BYTES, Math.min(sealed.length, (seq + 1) * MAX_CHUNK_BYTES));
    out.push({
      type: 'media',
      action: 'chunk',
      blobId: String(meta.blobId),
      seq,
      total,
      sha256,
      chunkSha256: sha256Hex(chunk),
      kind: meta.kind || 'file',
      name: meta.name || '',
      seconds: Number(meta.seconds || 0),
      bytes: sealed.length,
      b64: chunk.toString('base64')
    });
  }
  return { sha256, total, bytes: sealed.length, chunks: out };
}

export function syncMessage(meta, sealed) {
  return {
    type: 'media',
    action: 'sync',
    blobId: String(meta.blobId),
    total: Math.ceil(sealed.length / MAX_CHUNK_BYTES),
    sha256: sha256Hex(sealed),
    bytes: sealed.length,
    kind: meta.kind || 'file',
    name: meta.name || '',
    seconds: Number(meta.seconds || 0)
  };
}

export class MediaAssembler {
  constructor(opts = {}) {
    this.maxChunkBytes = opts.maxChunkBytes || MAX_CHUNK_BYTES;
    this.maxChunks = opts.maxChunks || MAX_BLOB_CHUNKS;
    this.ingestCeiling = opts.ingestCeiling || MAX_BLOB_BYTES;
    this.onLog = opts.onLog || (() => {});
    this.onComplete = opts.onComplete || (() => {});
    this.blobs = new Map();
    this.oversizeCount = 0;
    this.ingestCount = 0;
    this.corruptCount = 0;
    this.stored = new Map();
  }

  log(line) {
    this.ingestCount++;
    try { this.onLog(line); } catch {}
  }

  reject(blobId, seq, reason) {
    return { type: 'mediaAck', blobId, seq, ok: false, reason };
  }

  accept(msg) {
    const blobId = String(msg.blobId || '');
    if (!blobId || blobId.length > 128) return this.reject(blobId, msg.seq, 'bad blobId');
    const total = Number(msg.total);
    const seq = Number(msg.seq);
    if (!Number.isInteger(total) || total < 1 || total > this.maxChunks) {
      this.oversizeCount++;
      this.log(`ingest oversize blob=${blobId} total=${total} maxChunks=${this.maxChunks} count=${this.oversizeCount}`);
      return this.reject(blobId, seq, 'oversize');
    }
    if (!Number.isInteger(seq) || seq < 0 || seq >= total) return this.reject(blobId, seq, 'bad seq');
    let chunk;
    try { chunk = Buffer.from(String(msg.b64 || ''), 'base64'); } catch { return this.reject(blobId, seq, 'corrupt'); }
    if (chunk.length === 0 || chunk.length > this.maxChunkBytes) {
      this.oversizeCount++;
      this.log(`ingest oversize chunk=${chunk.length} max=${this.maxChunkBytes} count=${this.oversizeCount}`);
      return this.reject(blobId, seq, 'oversize');
    }
    const chunkHash = sha256Hex(chunk);
    if (chunkHash !== String(msg.chunkSha256 || '')) {
      this.corruptCount++;
      this.log(`media corrupt chunk blob=${blobId} seq=${seq}`);
      return this.reject(blobId, seq, 'corrupt');
    }
    let st = this.blobs.get(blobId);
    if (!st) {
      st = { blobId, total, sha256: String(msg.sha256 || ''), kind: String(msg.kind || 'file'),
        name: String(msg.name || ''), seconds: Number(msg.seconds || 0), chunks: new Map(), complete: false };
      this.blobs.set(blobId, st);
    }
    if (st.total !== total || st.sha256 !== String(msg.sha256 || '')) {
      return this.reject(blobId, seq, 'mismatch');
    }
    if (st.chunks.has(seq)) {
      if (!st.chunks.get(seq).equals(chunk)) return this.reject(blobId, seq, 'corrupt');
      return { type: 'mediaAck', blobId, seq, ok: true, duplicate: true, have: this.have(st), complete: st.complete };
    }
    st.chunks.set(seq, chunk);
    let complete = false;
    if (st.chunks.size === st.total) {
      const parts = [];
      for (let i = 0; i < st.total; i++) parts.push(st.chunks.get(i) || Buffer.alloc(0));
      const whole = Buffer.concat(parts);
      const actual = sha256Hex(whole);
      if (actual !== st.sha256) {
        this.corruptCount++;
        this.log(`media hash mismatch blob=${blobId} expected=${st.sha256} actual=${actual}`);
        // Drop the just-accepted chunk so a sender retry can replace it; never
        // store a blob whose whole-blob SHA-256 failed.
        st.chunks.delete(seq);
        return { type: 'mediaAck', blobId, seq, ok: false, reason: 'hashMismatch', have: this.have(st) };
      }
      st.complete = true;
      const stored = { blobId, kind: st.kind, name: st.name, seconds: st.seconds, sha256: st.sha256,
        bytes: whole.length, total: st.total, sealed: whole };
      this.stored.set(blobId, stored);
      try { this.onComplete(stored); } catch {}
      complete = true;
    }
    return { type: 'mediaAck', blobId, seq, ok: true, have: this.have(st), complete };
  }

  sync(msg) {
    const blobId = String(msg.blobId || '');
    const st = this.blobs.get(blobId);
    if (!st) return { type: 'mediaAck', blobId, sync: true, ok: true, have: [], complete: false };
    if (String(msg.sha256 || '') !== st.sha256 || Number(msg.total) !== st.total) {
      return { type: 'mediaAck', blobId, sync: true, ok: false, reason: 'mismatch', have: [] };
    }
    return { type: 'mediaAck', blobId, sync: true, ok: true, have: this.have(st), complete: st.complete };
  }

  have(st) {
    return [...st.chunks.keys()].sort((a, b) => a - b);
  }
}

export function saveManifest(dir, manifest) {
  fs.mkdirSync(dir, { recursive: true });
  const file = path.join(dir, `${manifest.blobId}.manifest.json`);
  const tmp = file + '.tmp';
  fs.writeFileSync(tmp, JSON.stringify(manifest));
  fs.renameSync(tmp, file);
  return file;
}

export function loadManifests(dir) {
  if (!fs.existsSync(dir)) return [];
  const out = [];
  for (const name of fs.readdirSync(dir)) {
    if (!name.endsWith('.manifest.json')) continue;
    try { out.push(JSON.parse(fs.readFileSync(path.join(dir, name), 'utf8'))); } catch {}
  }
  return out;
}

export function deleteManifestAndSources(dir, manifest) {
  const files = [path.join(dir, `${manifest.blobId}.manifest.json`),
    path.join(dir, `${manifest.blobId}.sealed`)];
  if (manifest.sourceFile) files.push(manifest.sourceFile);
  for (const f of files) { try { fs.unlinkSync(f); } catch {} }
}

export function removeSourceAfterFinalAck(dir, manifest, finalAck) {
  if (!finalAck || finalAck.complete !== true || finalAck.ok !== true) return false;
  deleteManifestAndSources(dir, manifest);
  return true;
}

export class MediaTransfer {
  constructor({ dir, blobId, kind, name, seconds, sealed, sourceFile, sendAwait, retryDelaysMs = DEFAULT_BACKOFF_MS,
    maxAttempts = DEFAULT_MAX_ATTEMPTS, onLog = () => {} }) {
    this.dir = dir;
    this.blobId = String(blobId);
    this.kind = kind || 'file';
    this.name = name || '';
    this.seconds = Number(seconds || 0);
    this.sealed = sealed;
    this.sourceFile = sourceFile || null;
    this.sendAwait = sendAwait;
    this.retryDelaysMs = retryDelaysMs;
    this.maxAttempts = maxAttempts;
    this.onLog = onLog;
    this.sentCounts = {};
  }

  async prepare() {
    fs.mkdirSync(this.dir, { recursive: true });
    const sealedPath = path.join(this.dir, `${this.blobId}.sealed`);
    const manifestPath = path.join(this.dir, `${this.blobId}.manifest.json`);
    if (fs.existsSync(manifestPath) && fs.existsSync(sealedPath)) {
      this.manifest = JSON.parse(fs.readFileSync(manifestPath, 'utf8'));
      this.sealed = fs.readFileSync(sealedPath);
      this.manifest.sourceFile = this.manifest.sourceFile || this.sourceFile;
      return this.manifest;
    }
    if (!Buffer.isBuffer(this.sealed)) throw new Error('sealed required');
    fs.writeFileSync(sealedPath, this.sealed);
    const sha256 = sha256Hex(this.sealed);
    const total = Math.ceil(this.sealed.length / MAX_CHUNK_BYTES);
    this.manifest = { blobId: this.blobId, kind: this.kind, name: this.name, seconds: this.seconds,
      sha256, total, bytes: this.sealed.length, acked: [], sourceFile: this.sourceFile };
    saveManifest(this.dir, this.manifest);
    return this.manifest;
  }

  cleanupPermanently() {
    try { deleteManifestAndSources(this.dir, this.manifest); } catch {}
    this.cleanedUpPermanently = true;
  }

  async syncBroker() {
    let ack;
    for (let attempt = 1; attempt <= this.maxAttempts; attempt++) {
      try {
        ack = await this.sendAwait(syncMessage(this.manifest, this.sealed));
      } catch { ack = null; }
      if (ack && ack.type === 'mediaAck' && ack.sync) {
        if (!ack.ok) {
          this.cleanupPermanently();
          throw new Error('sync rejected: ' + ack.reason);
        }
        const have = new Set(Array.isArray(ack.have) ? ack.have : []);
        this.manifest.acked = this.manifest.acked.filter(s => have.has(s));
        saveManifest(this.dir, this.manifest);
        return ack;
      }
      await this.backoff(attempt);
    }
    this.cleanupPermanently();
    throw new Error('sync failed after retries');
  }

  async sendSeq(seq) {
    const chunks = chunkMedia(this.sealed, this.manifest).chunks;
    const msg = chunks[seq];
    let lastReason = '';
    for (let attempt = 1; attempt <= this.maxAttempts; attempt++) {
      this.sentCounts[seq] = (this.sentCounts[seq] || 0) + 1;
      let ack;
      try { ack = await this.sendAwait(msg); } catch (e) { lastReason = 'transport'; ack = null; }
      if (ack && ack.type === 'mediaAck' && ack.ok === true && Number(ack.seq) === seq) {
        if (!this.manifest.acked.includes(seq)) this.manifest.acked.push(seq);
        this.manifest.acked.sort((a, b) => a - b);
        saveManifest(this.dir, this.manifest);
        return ack;
      }
      lastReason = (ack && ack.reason) || lastReason || 'no ack';
      if (attempt < this.maxAttempts) await this.backoff(attempt);
    }
    this.cleanupPermanently();
    throw new Error(`chunk ${seq} failed after ${this.maxAttempts} attempts: ${lastReason}`);
  }

  async run() {
    await this.prepare();
    let ack = await this.syncBroker();
    if (ack.complete) {
      removeSourceAfterFinalAck(this.dir, this.manifest, { ok: true, complete: true });
      return { complete: true, bytes: this.sealed.length, attempts: this.sentCounts };
    }
    // Bounded recovery rounds: a relay restart loses partial chunks; sync reports
    // what the current relay has, then only missing chunks are resent.
    for (let round = 0; round < 4; round++) {
      const missing = [];
      for (let seq = 0; seq < this.manifest.total; seq++) {
        if (!this.manifest.acked.includes(seq)) missing.push(seq);
      }
      let finalAck = null;
      for (const seq of missing) {
        const a = await this.sendSeq(seq);
        if (seq === this.manifest.total - 1) finalAck = a;
      }
      if (finalAck && finalAck.complete === true && finalAck.ok === true) {
        removeSourceAfterFinalAck(this.dir, this.manifest, finalAck);
        return { complete: true, bytes: this.sealed.length, attempts: this.sentCounts, recoveryRounds: round };
      }
      const s = await this.syncBroker();
      if (s.complete) {
        removeSourceAfterFinalAck(this.dir, this.manifest, { ok: true, complete: true });
        return { complete: true, bytes: this.sealed.length, attempts: this.sentCounts, recoveryRounds: round };
      }
      if (missing.length === 0) {
        // Relay has all chunks it knows about but is not complete; resyncing will
        // only change state if it lost partial chunks; bound the loop.
        continue;
      }
    }
    throw new Error('relay did not complete after reconnect recovery');
  }

  async backoff(attempt) {
    const ms = this.retryDelaysMs[Math.min(attempt - 1, this.retryDelaysMs.length - 1)] || 0;
    if (ms > 0) await new Promise(r => setTimeout(r, ms));
  }
}
