import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');

function md5(p) {
  return crypto.createHash('md5').update(fs.readFileSync(path.join(ROOT, p))).digest('hex');
}

test('dashboard copies are byte-identical', () => {
  assert.equal(md5('dashboard/index.html'), md5('android/app/src/main/assets/index.html'));
});
