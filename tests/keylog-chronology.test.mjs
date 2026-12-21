import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

const html = fs.readFileSync(new URL('../server/public/index.html', import.meta.url), 'utf8');
const m = html.match(/\/\* l360-testable-begin \*\/([\s\S]*?)\/\* l360-testable-end \*\//);
assert.ok(m, 'testable block markers missing in index.html');

function load(overrides = {}) {
  const sandbox = {
    location: { protocol: 'http:' },
    state: { clips: [], alerts: [], log: [], shots: [] },
    places: [],
    addrcache: {},
    trim() {},
    persist() {},
    renderClips() {},
    renderAlerts() {},
    renderLog() {},
    paintListen() {},
    setStatus(s) { sandbox.lastStatus = s; },
    document: { getElementById() { return null; } },
    window: {},
    setTimeout,
    clearTimeout,
    ...overrides
  };
  vm.createContext(sandbox);
  vm.runInContext(m[1], sandbox);
  return sandbox;
}

test('keylog sorts by actual capture time across out-of-order/backfill inserts and preserves session', () => {
  const s = load();
  assert.equal(s.addLog(['old edit'], 'd1', { type: 'keys', at: 5000, ats: [1700000001000], lineIds: ['id-old'], sessions: ['s1'] }), 1);
  assert.equal(s.addLog(['new edit'], 'd1', { type: 'keys', at: 5000, ats: [1700000003000], lineIds: ['id-new'], sessions: ['s2'] }), 1);
  assert.equal(s.addLog(['middle backfill'], 'd1', { type: 'keys', at: 5000, ats: [1700000002000], lineIds: ['id-mid'], sessions: ['s3'] }), 1);
  let rows = Array.from(s.keylogEntries(s.state.log, {}));
  assert.deepEqual(rows.map(r => r.text), ['new edit', 'middle backfill', 'old edit']);
  assert.deepEqual(rows.map(r => r.t), [1700000003000, 1700000002000, 1700000001000]);
  assert.deepEqual(rows.map(r => r.session), ['s2', 's3', 's1']);
  // Replay/retry of an old id keeps its original timestamp and does not duplicate/reorder.
  assert.equal(s.addLog(['new edit'], 'd1', { type: 'keys', at: 5000, ats: [1700000009999], lineIds: ['id-new'] }), 0);
  rows = Array.from(s.keylogEntries(s.state.log, {}));
  assert.deepEqual(rows.map(r => r.text), ['new edit', 'middle backfill', 'old edit']);
  assert.deepEqual(rows.map(r => r.t), [1700000003000, 1700000002000, 1700000001000]);
});

test('keylog snapshot keyAts/keySessions backfill preserves capture time and stable ordering', () => {
  const s = load();
  const snap = {
    type: 'snapshot', dev: 'd1',
    keys: ['newest', 'middle', 'oldest'],
    keyIds: ['snap-3', 'snap-2', 'snap-1'],
    keyAts: [1700000003000, 1700000002000, 1700000001000],
    keySessions: ['s3', 's2', 's1']
  };
  assert.equal(s.appendKeys(snap, 999999999999), 3);
  let rows = Array.from(s.keylogEntries(s.state.log, {}));
  assert.deepEqual(rows.map(r => r.text), ['newest', 'middle', 'oldest']);
  assert.deepEqual(rows.map(r => r.t), [1700000003000, 1700000002000, 1700000001000]);
  assert.deepEqual(rows.map(r => r.session), ['s3', 's2', 's1']);
  // A newer live edit at a later capture time appears first even though the relay arrived later.
  s.addLog(['live newest'], 'd1', { type: 'keys', ats: [1700000004000], lineIds: ['snap-4'], sessions: ['s4'] });
  rows = Array.from(s.keylogEntries(s.state.log, {}));
  assert.deepEqual(rows.map(r => r.text), ['live newest', 'newest', 'middle', 'oldest']);
  // Snapshot retry and late duplicate snapshot cannot duplicate or regress timestamps.
  assert.equal(s.appendKeys(snap, 1), 0);
  const older = { type: 'snapshot', dev: 'd1', keys: ['oldest'], keyIds: ['snap-1'], keyAts: [1], keySessions: ['legacy'] };
  assert.equal(s.appendKeys(older, 2), 0);
});

test('keylog tie-breaking is stable for equal timestamps and repeated callbacks', () => {
  const s = load();
  s.addLog(['first'], 'd1', { type: 'keys', ats: [1700000000000], lineIds: ['tie-1'] });
  s.addLog(['second'], 'd1', { type: 'keys', ats: [1700000000000], lineIds: ['tie-2'] });
  s.addLog(['first'], 'd1', { type: 'keys', ats: [1700000000000], lineIds: ['tie-1'] });
  const a = Array.from(s.keylogEntries(s.state.log, {})).map(r => r.text);
  const b = Array.from(s.keylogEntries(s.state.log, {})).map(r => r.text);
  assert.deepEqual(a, ['second', 'first']);
  assert.deepEqual(b, a);
});

test('every keylog renderer/summary uses capture-time comparison', () => {
  assert.match(m[1], /function keylogCompare/);
  assert.match(m[1], /function keylogEntries[\s\S]*keylogCompare\(b, a\)/);
  assert.match(html, /function renderLog\(\) \{[\s\S]*sort\(keylogCompare\)/);
  assert.match(html, /var rows=state\.log\.filter\(visible\)\.slice\(\)\.sort\(keylogCompare\)/);
  assert.match(html, /var keyRows = state\.log\.filter[\s\S]*keylogCompare\(b, a\)/);
});
