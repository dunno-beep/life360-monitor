#!/usr/bin/env node
// Deterministically generates the shared Swift/Java WireCrypto conformance fixture.
import crypto from 'node:crypto';
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const PROTOCOL = path.join(ROOT, 'android/app/src/main/java/com/synci/app/Protocol.java');
const OUT = path.join(ROOT, 'tests/fixtures/wire-conformance.json');

function deviceToken() {
  const source = fs.readFileSync(PROTOCOL, 'utf8');
  const match = source.match(/DEVICE_TOKEN\s*=\s*"([0-9a-fA-F]+)"/);
  if (!match) throw new Error(`DEVICE_TOKEN not found in ${PROTOCOL}`);
  return match[1];
}

function deriveKey(token) {
  return Buffer.from(crypto.hkdfSync('sha256', Buffer.from(token, 'utf8'),
    Buffer.from('sync2', 'utf8'), Buffer.from('wire', 'utf8'), 32));
}

function nonce(direction, counter) {
  const out = Buffer.alloc(12);
  const tagged = (BigInt(direction & 1) << 63n) | (BigInt(counter) & 0x7fffffffffffffffn);
  out.writeBigUInt64BE(tagged, 0);
  out.writeUInt32BE(0, 8);
  return out;
}

function seal(key, object, direction, counter) {
  const iv = nonce(direction, counter);
  const cipher = crypto.createCipheriv('aes-256-gcm', key, iv);
  const ciphertext = Buffer.concat([
    cipher.update(JSON.stringify(object), 'utf8'),
    cipher.final(),
    cipher.getAuthTag()
  ]);
  return Buffer.concat([iv, ciphertext]);
}

function step(frame, direction, expect) {
  return { frame_b64: frame.toString('base64'), direction, expect };
}

function ok(duplicate, idSeen, counter) {
  return { ok: true, duplicate, idSeen, counter };
}

function fail(error) {
  return { ok: false, error };
}

function build() {
  const key = deriveKey(deviceToken());
  const frame = (object, direction, counter) => seal(key, object, direction, counter);

  const valid = frame({ id: 'valid-1', type: 'diag', line: 'hello' }, 0, 1);

  const tampered = Buffer.from(frame({ id: 'tamper-1', type: 'diag', line: 'tamper' }, 0, 1));
  tampered[tampered.length - 1] ^= 0x01;

  const truncated = frame({ id: 'truncated-1', type: 'diag', line: 'cut' }, 0, 1).subarray(0, 20);
  const wrongDirection = frame({ id: 'wrong-dir-1', type: 'diag', line: 'dir' }, 1, 1);

  const resyncBase = frame({ id: 'resync-base', type: 'diag', line: 'base' }, 0, 5);
  const resyncLow = frame({ id: 'resync-low', type: 'diag', line: 'low' }, 0, 2);

  const seenHigh = frame({ id: 'seen-low', type: 'diag', line: 'high' }, 0, 5);
  const seenLow = frame({ id: 'seen-low', type: 'diag', line: 'low' }, 0, 3);

  const orderedFirst = frame({ id: 'order-1', type: 'diag', line: 'one' }, 0, 1);
  const orderedSecond = frame({ id: 'order-2', type: 'diag', line: 'two' }, 0, 2);

  return {
    scenarios: [
      {
        name: 'valid frame, direction 0, unseen id, counter 1',
        steps: [
          step(valid, 0, ok(false, false, 1))
        ]
      },
      {
        name: 'same frame replayed',
        steps: [
          step(valid, 0, ok(false, false, 1)),
          step(valid, 0, ok(true, true, 1))
        ]
      },
      {
        name: 'unseen id with counter below high-water (epoch resync)',
        steps: [
          step(resyncBase, 0, ok(false, false, 5)),
          step(resyncLow, 0, ok(false, false, 2))
        ]
      },
      {
        name: 'seen id with counter below high-water',
        steps: [
          step(seenHigh, 0, ok(false, false, 5)),
          step(seenLow, 0, fail('duplicateId'))
        ]
      },
      {
        name: 'tampered ciphertext',
        steps: [
          step(tampered, 0, fail('decryptFailed'))
        ]
      },
      {
        name: 'truncated frame',
        steps: [
          step(truncated, 0, fail('malformed'))
        ]
      },
      {
        name: 'frame with wrong direction bit',
        steps: [
          step(wrongDirection, 0, fail('badDirection'))
        ]
      },
      {
        name: 'two frames in order then first replayed',
        steps: [
          step(orderedFirst, 0, ok(false, false, 1)),
          step(orderedSecond, 0, ok(false, false, 2)),
          step(orderedFirst, 0, fail('duplicateId'))
        ]
      }
    ]
  };
}

const fixture = build();
fs.mkdirSync(path.dirname(OUT), { recursive: true });
fs.writeFileSync(OUT, `${JSON.stringify(fixture, null, 2)}\n`);
process.stdout.write(`wrote ${path.relative(ROOT, OUT)} (${fixture.scenarios.length} scenarios)\n`);
