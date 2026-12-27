import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import os from 'node:os';
import path from 'node:path';
import {
  MAX_CHUNK_BYTES, MediaAssembler, MediaTransfer, chunkMedia, sha256Hex, syncMessage, saveManifest, loadManifests
} from '../tools/media-chunk.mjs';

const FAST = [1, 1, 1, 1, 1];

class FakeBroker {
  constructor(opts = {}) {
    this.assembler = new MediaAssembler({ onLog: opts.onLog, onComplete: (x) => { this.completed.push(x); } });
    this.completed = [];
    this.drop = opts.drop || {};
    this.corrupt = opts.corrupt || {};
    this.duplicate = opts.duplicate || {};
    this.calls = [];
    this.accepted = [];
  }
  async sendAwait(msg) {
    if (msg.type === 'media' && msg.action === 'sync') {
      this.calls.push({ action: 'sync' });
      return this.assembler.sync(msg);
    }
    const seq = Number(msg.seq);
    this.calls.push({ action: 'chunk', seq });
    if ((this.drop[seq] || 0) > 0) {
      this.drop[seq]--;
      return null; // lost chunk -> sender retries only this seq
    }
    let payload = msg;
    if ((this.corrupt[seq] || 0) > 0) {
      this.corrupt[seq]--;
      payload = { ...msg, b64: Buffer.from(Buffer.from(msg.b64, 'base64').map((b, i) => i === 0 ? b ^ 0xff : b)).toString('base64') };
      // Keep chunkSha256 as the original so the broker flags the corruption.
    }
    const ack = this.assembler.accept(payload);
    if (ack.ok) this.accepted.push(seq);
    if ((this.duplicate[seq] || 0) > 0) {
      this.duplicate[seq]--;
      const dupAck = this.assembler.accept(msg);
      assert.equal(dupAck.ok, true);
      assert.equal(dupAck.duplicate, true);
    }
    return ack;
  }
}

function makeSealed(n, seed = 7) {
  return Buffer.from(Array.from({ length: n }, (_, i) => (i * 31 + seed) % 251));
}
function tmpDir() {
  return fs.mkdtempSync(path.join(os.tmpdir(), 'sync2-media-'));
}
function sourceFile(dir, name, bytes) {
  const f = path.join(dir, name);
  fs.writeFileSync(f, bytes);
  return f;
}

test('chunking: <=256 KiB chunks, blobId/seq/total/sha256, whole blob sealed once', () => {
  let sealCalls = 0;
  let counter = 0;
  function sealWhole(blob) {
    sealCalls++;
    counter++;
    return Buffer.concat([Buffer.from('nonce'), blob]); // stand-in sealed ciphertext
  }
  const plain = makeSealed(700 * 1024);
  const sealed = sealWhole(plain);
  const meta = { blobId: 'blob-1', kind: 'clip', name: 'test.wav', seconds: 30 };
  const { chunks, sha256, total } = chunkMedia(sealed, meta);
  assert.equal(sealCalls, 1);
  assert.equal(counter, 1);
  assert.equal(sha256, sha256Hex(sealed));
  assert.equal(total, 3);
  assert.ok(chunks.every(c => Buffer.from(c.b64, 'base64').length <= MAX_CHUNK_BYTES));
  assert.deepEqual(chunks.map(c => c.seq), [0, 1, 2]);
  assert.ok(chunks.every(c => c.blobId === 'blob-1' && c.total === 3 && c.sha256 === sha256));
  assert.equal(Buffer.concat(chunks.map(c => Buffer.from(c.b64, 'base64'))).equals(sealed), true);
  assert.ok(chunks.every(c => c.chunkSha256 === sha256Hex(Buffer.from(c.b64, 'base64'))));
});

test('lost chunk: retry only failure, max 5, recovers, source deleted only after final ack', async () => {
  const dir = tmpDir();
  const src = sourceFile(dir, 'src.bin', Buffer.from('source'));
  const sealed = makeSealed(640 * 1024);
  const broker = new FakeBroker({ drop: { 1: 2 } });
  const t = new MediaTransfer({ dir, blobId: 'lost', kind: 'clip', name: 'lost.wav', seconds: 30,
    sealed, sourceFile: src, sendAwait: x => broker.sendAwait(x), retryDelaysMs: FAST });
  const res = await t.run();
  assert.equal(res.complete, true);
  assert.equal(t.sentCounts[0], 1);
  assert.equal(t.sentCounts[1], 3);
  assert.equal(t.sentCounts[2], 1);
  assert.equal(fs.existsSync(src), false);
  assert.equal(broker.completed.length, 1);
  assert.equal(broker.completed[0].sealed.equals(sealed), true);
});

test('chunk retries stop at max 5 and keep source + manifest for later resume', async () => {
  const dir = tmpDir();
  const src = sourceFile(dir, 'src.bin', Buffer.from('source-keep'));
  const sealed = makeSealed(600 * 1024);
  const broker = new FakeBroker({ drop: { 1: 99 } });
  const t = new MediaTransfer({ dir, blobId: 'max5', kind: 'clip', name: 'max5.wav', sealed,
    sourceFile: src, sendAwait: x => broker.sendAwait(x), retryDelaysMs: FAST });
  await assert.rejects(() => t.run(), /failed after 5 attempts/);
  assert.equal(t.sentCounts[1], 5);
  assert.equal(fs.existsSync(src), true);
  assert.equal(loadManifests(dir).length, 1);
  // Fix broker and resume with a new transfer instance.
  broker.drop[1] = 0;
  const resumed = new MediaTransfer({ dir, blobId: 'max5', kind: 'clip', name: 'max5.wav', sealed: null,
    sourceFile: src, sendAwait: x => broker.sendAwait(x), retryDelaysMs: FAST });
  const res = await resumed.run();
  assert.equal(res.complete, true);
  assert.equal(fs.existsSync(src), false);
});

test('corrupted chunk: rejected by hash, sender retries, then recovers', async () => {
  const dir = tmpDir();
  const src = sourceFile(dir, 'src.bin', Buffer.from('source-corrupt'));
  const sealed = makeSealed(800 * 1024);
  const broker = new FakeBroker({ corrupt: { 1: 1 } });
  const t = new MediaTransfer({ dir, blobId: 'corrupt', kind: 'photo', name: 'p.jpg', sealed,
    sourceFile: src, sendAwait: x => broker.sendAwait(x), retryDelaysMs: FAST });
  const res = await t.run();
  assert.equal(res.complete, true);
  assert.equal(t.sentCounts[1], 2);
  assert.equal(broker.assembler.corruptCount, 1);
  assert.equal(fs.existsSync(src), false);
  assert.equal(broker.completed[0].sealed.equals(sealed), true);
});

test('duplicated chunk: duplicate ack is idempotent and storage completes once', async () => {
  const dir = tmpDir();
  const src = sourceFile(dir, 'src.bin', Buffer.from('source-dup'));
  const sealed = makeSealed(600 * 1024);
  const broker = new FakeBroker({ duplicate: { 1: 1 } });
  const t = new MediaTransfer({ dir, blobId: 'dup', kind: 'clip', name: 'dup.wav', sealed,
    sourceFile: src, sendAwait: x => broker.sendAwait(x), retryDelaysMs: FAST });
  const res = await t.run();
  assert.equal(res.complete, true);
  assert.equal(broker.completed.length, 1);
  assert.equal(broker.assembler.stored.size, 1);
  assert.equal(fs.existsSync(src), false);
});

test('out-of-order chunks: accepted and reassembled only after whole-blob hash verification', () => {
  const sealed = makeSealed(700 * 1024);
  const { chunks, sha256 } = chunkMedia(sealed, { blobId: 'ooo', kind: 'clip', name: 'ooo.wav' });
  let completed = null;
  const asm = new MediaAssembler({ onComplete: (x) => { completed = x; } });
  const acks = [];
  for (const seq of [2, 0, 1]) acks.push(asm.accept(chunks[seq]));
  assert.equal(acks[0].ok, true);
  assert.equal(acks[0].complete, false);
  assert.deepEqual(acks[2].have, [0, 1, 2]);
  assert.equal(acks[2].complete, true);
  assert.equal(completed.sha256, sha256);
  assert.equal(completed.sealed.equals(sealed), true);
});

test('app killed mid-send: manifest resumes and sends only missing chunks', async () => {
  const dir = tmpDir();
  const src = sourceFile(dir, 'src.bin', Buffer.from('source-resume'));
  const sealed = makeSealed(900 * 1024);
  const broker = new FakeBroker();
  const t1 = new MediaTransfer({ dir, blobId: 'resume', kind: 'clip', name: 'resume.wav', sealed,
    sourceFile: src, sendAwait: x => broker.sendAwait(x), retryDelaysMs: FAST });
  await t1.prepare();
  const chunks = chunkMedia(sealed, t1.manifest).chunks;
  await t1.sendSeq(0);
  await t1.sendSeq(1);
  assert.equal(fs.existsSync(src), true);
  assert.deepEqual(t1.manifest.acked, [0, 1]);
  // "Kill": drop t1; new instance reads manifest + sealed blob from disk.
  const t2 = new MediaTransfer({ dir, blobId: 'resume', kind: 'clip', name: 'resume.wav', sealed: null,
    sourceFile: src, sendAwait: x => broker.sendAwait(x), retryDelaysMs: FAST });
  const res = await t2.run();
  assert.equal(res.complete, true);
  assert.equal(t2.sentCounts[0], undefined);
  assert.equal(t2.sentCounts[1], undefined);
  assert.equal(t2.sentCounts[2], 1);
  assert.equal(broker.completed[0].sealed.equals(sealed), true);
  assert.equal(fs.existsSync(src), false);
  assert.equal(loadManifests(dir).length, 0);
  assert.equal(chunks.length, 4);
});

test('relay restart mid-transfer: sync sees empty relay, sender resends all chunks and completes', async () => {
  const dir = tmpDir();
  const src = sourceFile(dir, 'src.bin', Buffer.from('source-relay-restart'));
  const sealed = makeSealed(800 * 1024);
  const broker = new FakeBroker();
  const t1 = new MediaTransfer({ dir, blobId: 'relay-restart', kind: 'clip', name: 'rr.wav', sealed,
    sourceFile: src, sendAwait: x => broker.sendAwait(x), retryDelaysMs: FAST });
  await t1.prepare();
  await t1.sendSeq(0);
  assert.equal(fs.existsSync(src), true);
  // Relay process restarts: in-memory partial chunks are gone.
  broker.assembler = new MediaAssembler({ onComplete: (x) => broker.completed.push(x) });
  const t2 = new MediaTransfer({ dir, blobId: 'relay-restart', kind: 'clip', name: 'rr.wav', sealed: null,
    sourceFile: src, sendAwait: x => broker.sendAwait(x), retryDelaysMs: FAST });
  const res = await t2.run();
  assert.equal(res.complete, true);
  assert.equal(t2.sentCounts[0], 1);
  assert.equal(t2.sentCounts[3], 1);
  assert.equal(broker.completed.length, 1);
  assert.equal(broker.completed[0].sealed.equals(sealed), true);
  assert.equal(fs.existsSync(src), false);
});

test('5 MB blob completes over the broker with loss and retry', async () => {
  const dir = tmpDir();
  const src = sourceFile(dir, 'big.bin', Buffer.from('big-source'));
  const sealed = makeSealed(5 * 1024 * 1024, 13);
  const broker = new FakeBroker({ drop: { 7: 1 } });
  const t = new MediaTransfer({ dir, blobId: 'five-mb', kind: 'file', name: 'big.bin', sealed,
    sourceFile: src, sendAwait: x => broker.sendAwait(x), retryDelaysMs: FAST });
  const res = await t.run();
  assert.equal(res.complete, true);
  assert.equal(broker.completed.length, 1);
  assert.equal(broker.completed[0].bytes, 5 * 1024 * 1024);
  assert.equal(sha256Hex(broker.completed[0].sealed), sha256Hex(sealed));
  assert.ok(broker.calls.filter(x => x.action === 'chunk').length >= 20);
  assert.equal(fs.existsSync(src), false);
});

test('ingest ceiling: oversize chunk/total increments counter and logs instead of dropping silently', () => {
  const logs = [];
  const asm = new MediaAssembler({ onLog: l => logs.push(l) });
  const a1 = asm.accept({ blobId: 'too-big', seq: 0, total: 9999, sha256: 'x', chunkSha256: 'x', b64: 'AA==' });
  assert.equal(a1.ok, false);
  assert.equal(a1.reason, 'oversize');
  const bigChunk = Buffer.alloc(MAX_CHUNK_BYTES + 1, 1);
  const a2 = asm.accept({ blobId: 'too-big-chunk', seq: 0, total: 1, sha256: sha256Hex(bigChunk),
    chunkSha256: sha256Hex(bigChunk), b64: bigChunk.toString('base64') });
  assert.equal(a2.ok, false);
  assert.equal(a2.reason, 'oversize');
  assert.equal(asm.oversizeCount, 2);
  assert.ok(logs.some(l => l.includes('ingest oversize')) && logs.some(l => l.includes('count=2')));
});

test('whole-blob hash mismatch is rejected before storage', () => {
  const sealed = makeSealed(300 * 1024);
  const chunks = chunkMedia(sealed, { blobId: 'badhash', kind: 'clip', name: 'x.wav' }).chunks
    .map(c => ({ ...c, sha256: '0'.repeat(64) }));
  let stored = false;
  const asm = new MediaAssembler({ onComplete: () => { stored = true; } });
  const a0 = asm.accept(chunks[0]);
  assert.equal(a0.ok, true);
  const a1 = asm.accept(chunks[1]);
  assert.equal(a1.ok, false);
  assert.equal(a1.reason, 'hashMismatch');
  assert.equal(stored, false);
});
