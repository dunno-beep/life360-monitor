import test from 'node:test';
import assert from 'node:assert/strict';
import crypto from 'node:crypto';
import { createMockRelay } from '../tools/mock-relay.mjs';

const MAGIC = Buffer.from('S2CL', 'ascii');

function derive(token) {
  return Buffer.from(crypto.hkdfSync('sha256', Buffer.from(token, 'utf8'), Buffer.from('sync2', 'utf8'), Buffer.from('wire', 'utf8'), 32));
}
function nonce(direction, counter) {
  const b = Buffer.alloc(12);
  b.writeUInt32BE(Math.floor(counter / 0x100000000) & 0x7fffffff, 0);
  if (direction & 1) b[0] |= 0x80;
  b.writeUInt32BE(counter >>> 0, 4);
  return b;
}
function seal(key, obj, direction, counter) {
  const iv = nonce(direction, counter);
  const c = crypto.createCipheriv('aes-256-gcm', key, iv);
  const ct = Buffer.concat([c.update(JSON.stringify(obj)), c.final(), c.getAuthTag()]);
  return Buffer.concat([iv, ct]);
}
function open(key, frame, direction, high, seen) {
  assert.ok(frame.length >= 28, 'frame length');
  const n = frame.subarray(0, 12);
  const dir = (n[0] & 0x80) ? 1 : 0;
  const counter = Number(n.readBigUInt64BE(0) & 0x7fffffffffffffffn);
  assert.equal(dir, direction & 1, 'direction tag');
  assert.equal(n.readUInt32BE(8), 0, 'nonce zero suffix');
  assert.ok(counter > high[direction], 'counter regression');
  const d = crypto.createDecipheriv('aes-256-gcm', key, n);
  d.setAuthTag(frame.subarray(frame.length - 16));
  const plain = Buffer.concat([d.update(frame.subarray(12, frame.length - 16)), d.final()]).toString('utf8');
  const obj = JSON.parse(plain);
  if (obj.id) {
    assert.ok(!seen.includes(obj.id), 'replay id');
    seen.push(obj.id);
    while (seen.length > 64) seen.shift();
  }
  high[direction] = counter;
  return obj;
}
function sealClip(key, bytes) {
  const iv = crypto.randomBytes(12);
  const c = crypto.createCipheriv('aes-256-gcm', key, iv);
  return Buffer.concat([MAGIC, iv, c.update(bytes), c.final(), c.getAuthTag()]);
}
function openClip(key, blob) {
  assert.ok(blob.length >= 32 && blob.subarray(0, 4).equals(MAGIC), 'clip magic');
  const iv = blob.subarray(4, 16);
  const d = crypto.createDecipheriv('aes-256-gcm', key, iv);
  d.setAuthTag(blob.subarray(blob.length - 16));
  return Buffer.concat([d.update(blob.subarray(16, blob.length - 16)), d.final()]);
}

test('wire crypto spec: hkdf salt sync2/info wire, nonce layout, tamper, regression, replay', () => {
  const key = derive('unit-token');
  assert.equal(key.length, 32);
  assert.equal(nonce(0, 1)[0], 0x00);
  assert.equal(nonce(1, 1)[0], 0x80);
  assert.deepEqual([...nonce(0, 1).subarray(8)], [0, 0, 0, 0]);

  const frame = seal(key, { id: 'm1', type: 'diag', line: 'hello' }, 0, 1);
  const high = [0, 0], seen = [];
  const obj = open(key, frame, 0, high, seen);
  assert.equal(obj.line, 'hello');
  assert.equal(high[0], 1);

  const tampered = Buffer.from(frame);
  tampered[tampered.length - 1] ^= 1;
  assert.throws(() => open(key, tampered, 0, [0, 0], []));

  const f1 = seal(key, { id: 'r1' }, 0, 1);
  const f2 = seal(key, { id: 'r2' }, 0, 2);
  const h2 = [0, 0], s2 = [];
  open(key, f2, 0, h2, s2);
  assert.throws(() => open(key, f1, 0, h2, s2));

  const h3 = [0, 0], s3 = [];
  open(key, seal(key, { id: 'dup' }, 0, 1), 0, h3, s3);
  assert.throws(() => open(key, seal(key, { id: 'dup' }, 0, 2), 0, h3, s3));

  const h4 = [0, 0], s4 = [];
  for (let i = 0; i < 70; i++) open(key, seal(key, { id: `id-${i}` }, 0, i + 1), 0, h4, s4);
  assert.equal(s4.length, 64);
  assert.equal(s4[s4.length - 1], 'id-69');
});

test('clip crypto spec: magic S2CL, tamper and wrong magic rejected', () => {
  const key = derive('unit-token');
  const data = Buffer.from('RIFF0000WAVEdata');
  const blob = sealClip(key, data);
  assert.deepEqual(blob.subarray(0, 4), MAGIC);
  assert.deepEqual(openClip(key, blob), data);
  const badMagic = Buffer.from(blob); badMagic[0] = 0;
  assert.throws(() => openClip(key, badMagic));
  const badTag = Buffer.from(blob); badTag[badTag.length - 1] ^= 1;
  assert.throws(() => openClip(key, badTag));
});

test('mock relay diag route is bearer-gated for POST, tolerant for GET, CORS on success and error', async () => {
  const relay = createMockRelay();
  const port = await relay.start(0);
  try {
    const base = `http://127.0.0.1:${port}`;
    const bad = await fetch(`${base}/diag`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ line: 'nope' }) });
    assert.equal(bad.status, 403);
    assert.equal(bad.headers.get('access-control-allow-origin'), '*');
    const ok = await fetch(`${base}/diag`, { method: 'POST', headers: { Authorization: 'Bearer dev', 'Content-Type': 'application/json' }, body: JSON.stringify({ line: 'diag-ok' }) });
    assert.equal(ok.status, 200);
    assert.equal(ok.headers.get('access-control-allow-origin'), '*');
    const get = await fetch(`${base}/diag`);
    assert.equal(get.status, 200);
    assert.equal(get.headers.get('access-control-allow-origin'), '*');
    const body = await get.json();
    assert.ok(body.lines.includes('diag-ok'));
    const health = await fetch(`${base}/health`);
    assert.equal(health.status, 200);
    assert.equal((await health.json()).ok, true);
    const keys = await fetch(`${base}/keys`, { method: 'POST', headers: { Authorization: 'Bearer dev', 'Content-Type': 'application/json' }, body: JSON.stringify({ lines: ['a'] }) });
    assert.equal(keys.status, 200);
    assert.equal(relay.keys.includes('a'), true);
  } finally {
    await relay.close();
  }
});
