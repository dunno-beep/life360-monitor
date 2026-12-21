import test from 'node:test';
import assert from 'node:assert/strict';

async function loadParser() {
  const candidates = ['../server/version.js', '../server/protocol.js', '../server/public/version.js'];
  for (const rel of candidates) {
    try {
      const mod = await import(new URL(rel, import.meta.url));
      if (typeof mod.parseChannel === 'function') return mod.parseChannel;
    } catch {}
  }
  throw new Error('parseChannel(text) parser not found in shared downstream modules');
}

test('parseChannel accepts digits, surrounding whitespace and BOM', async () => {
  const parseChannel = await loadParser();
  assert.equal(parseChannel('209'), 209);
  assert.equal(parseChannel(' 209\n'), 209);
  assert.equal(parseChannel('\uFEFF209'), 209);
});

test('parseChannel accepts integral .0 form and rejects prose', async () => {
  const parseChannel = await loadParser();
  assert.equal(parseChannel('209.0'), 209);
  assert.equal(parseChannel('build 209'), null);
});

test('parseChannel rejects empty, null, HTML and negative values', async () => {
  const parseChannel = await loadParser();
  assert.equal(parseChannel(''), null);
  assert.equal(parseChannel(null), null);
  assert.equal(parseChannel('<html>404</html>'), null);
  assert.equal(parseChannel('-3'), null);
  assert.equal(parseChannel('1'), 1);
});

test('parseChannel enforces upper bound', async () => {
  const parseChannel = await loadParser();
  assert.equal(parseChannel('999999999'), 999999999);
  assert.equal(parseChannel('1000000000'), null);
});
