import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import path from 'node:path';
import crypto from 'node:crypto';
import vm from 'node:vm';
import { fileURLToPath } from 'node:url';

const ROOT = path.resolve(path.dirname(fileURLToPath(import.meta.url)), '..');
const src = fs.readFileSync(path.join(ROOT, 'dashboard/index.html'), 'utf8');
const testable = src.match(/\/\* testable-begin \*\/([\s\S]*?)\/\* testable-end \*\//);
assert.ok(testable, 'dashboard testable block exists');
const sandbox = {};
vm.createContext(sandbox);
vm.runInContext(testable[1], sandbox);

function md5(p) {
  return crypto.createHash('md5').update(fs.readFileSync(path.join(ROOT, p))).digest('hex');
}

test('dashboard mic display keeps listening on and mic engine independent', () => {
  const a = sandbox.micPills({ on: true, engine: false });
  assert.equal(a.on, true);
  assert.equal(a.engine, false);
  assert.equal(a.labelOn, 'mic on: yes');
  assert.equal(a.labelEngine, 'engine: no');
  const b = sandbox.micPills({ on: false, engine: true });
  assert.equal(b.labelOn, 'mic on: no');
  assert.equal(b.labelEngine, 'engine: yes');
  const c = sandbox.micPills();
  assert.equal(c.labelOn, 'mic on: ?');
});

test('dashboard alert merge dedupes sorts newest first and caps at 200', () => {
  const merged = sandbox.mergeAlerts([{ at: 1, title: 'a', reason: 'r' }], [{ at: 2, title: 'b', reason: 'r' }, { at: 1, title: 'a', reason: 'r' }]);
  assert.equal(merged.map(x => x.title).join(','), 'b,a');
  const many = [];
  for (let i = 0; i < 250; i++) many.push({ at: i, title: 't' + i, reason: '' });
  assert.equal(sandbox.mergeAlerts([], many).length, 200);
});

test('dashboard source has tabs, IndexedDB, alert overlay, doctor and mic controls', () => {
  for (const needle of ["indexedDB.open('sync2'", 'data-p="live"', 'data-p="keylog"', 'data-p="alerts"', 'data-p="clips"', 'data-p="doctor"', 'data-p="config"', 'overlay', 'doctorBox', 'micEngine', 'micOn', 'clipboardBox', "t === 'clipboard'", "t === 'mediaStored'", 'readonlyMode', "get('readonly')", "'/health'", "'/ws" ]) {
    assert.ok(src.includes(needle), 'dashboard missing ' + needle);
  }
  assert.ok(src.includes("send({ id: 'ui-listen-'"), 'listen command');
  assert.ok(src.includes("cmd: 'stopListen'"), 'stopListen command');
  assert.ok(src.includes("cmd: 'snap'"), 'snap command');
});

test('dashboard single source and both Android asset copies are byte-identical', () => {
  assert.equal(md5('dashboard/index.html'), md5('android/app/src/main/assets/index.html'));
  assert.equal(md5('dashboard/index.html'), md5('android/app/src/main/assets/public/index.html'));
});
