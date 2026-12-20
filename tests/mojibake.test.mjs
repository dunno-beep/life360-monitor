import test from 'node:test';
import assert from 'node:assert/strict';
import { repair } from '../tools/repair-mojibake.mjs';

test('double-encoded apostrophe changes and decodes', () => {
  const r = repair('that\u00e2\u20ac\u2122s');
  assert.equal(r.changed, true);
  assert.equal(r.text, 'that\u2019s');
});

test('correct emoji row is left untouched', () => {
  const s = 'I \u2764\ufe0f that\u2019s \ud83d\ude00';
  const r = repair(s);
  assert.equal(r.changed, false);
  assert.equal(r.text, s);
});

test('already valid row without U+FFFD is untouched', () => {
  const s = 'hello world, that\u2019s valid';
  const r = repair(s);
  assert.equal(r.changed, false);
  assert.equal(r.text, s);
});
