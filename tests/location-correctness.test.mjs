import test from 'node:test';
import assert from 'node:assert/strict';
import fs from 'node:fs';
import vm from 'node:vm';

const html = fs.readFileSync(new URL('../server/public/index.html', import.meta.url), 'utf8');
const core = fs.readFileSync(new URL('../iphone/Engine.swift', import.meta.url), 'utf8');
const transport = fs.readFileSync(new URL('../iphone/TransportCore.swift', import.meta.url), 'utf8');
const m = html.match(/\/\* l360-testable-begin \*\/([\s\S]*?)\/\* l360-testable-end \*\//);
assert.ok(m, 'testable block markers missing in index.html');

function load(overrides = {}) {
  const where = { textContent: '' };
  const queue = [];
  const fetchCalls = [];
  const sandbox = {
    location: { protocol: 'http:' },
    state: { clips: [], alerts: [], log: [], shots: [], devs: [], sel: '*' },
    places: [],
    addrcache: {},
    whereSince: 0,
    document: { hidden: false, getElementById(id) { return id === 'where' ? where : null; } },
    window: {},
    B: {},
    TOK: 'v',
    trim() {},
    persist() {},
    renderAlerts() {},
    renderClips() {},
    renderLog() {},
    renderPlaces() {},
    paintListen() {},
    addAlert() {},
    refreshNoteData() {},
    lsSet() {},
    lsGet(k, d) { return d; },
    setTimeout(fn) { queue.push(fn); return queue.length; },
    clearTimeout() {},
    fetch(url) {
      let resolve;
      const p = new Promise(r => { resolve = r; });
      fetchCalls.push({ url, resolve });
      return p;
    },
    ...overrides
  };
  vm.createContext(sandbox);
  vm.runInContext(m[1], sandbox);
  sandbox.__where = where;
  sandbox.__queue = queue;
  sandbox.__fetchCalls = fetchCalls;
  return sandbox;
}

test('location state is per-device: markers and trails stay separate and device filter isolates', () => {
  const s = load();
  assert.equal(s.handleLoc({ lat: 10, lng: 20, dev: 'phone-a', t: 1700000000, addr: 'home' }, 1700000000000), true);
  assert.equal(s.handleLoc({ lat: 30, lng: 40, dev: 'phone-b', t: 1700000001, addr: 'work' }, 1700000001000), true);
  assert.deepEqual(Object.keys(s.locState).sort(), ['phone-a', 'phone-b']);
  assert.equal(s.locState['phone-a'].lat, 10);
  assert.equal(s.locState['phone-b'].lat, 30);
  assert.notEqual(s.locState['phone-a'].trail, s.locState['phone-b'].trail);
  s.state.sel = '*';
  s.renderWhere(1700000002000);
  assert.match(s.__where.textContent, /phone-a: home/);
  assert.match(s.__where.textContent, /phone-b: work/);
  s.state.sel = 'phone-b';
  s.renderWhere(1700000002000);
  assert.match(s.__where.textContent, /phone-b: work/);
  assert.doesNotMatch(s.__where.textContent, /phone-a/);

  s.handleLoc({ lat: 11, lng: 21, dev: 'phone-a', t: 1700000002, addr: 'new-home' }, 1700000002000);
  assert.equal(s.locState['phone-a'].lat, 11);
  assert.equal(s.locState['phone-b'].lat, 30, 'phone-a update does not overwrite phone-b');
  assert.equal(s.locState['phone-a'].trail.length, 2);
  assert.equal(s.locState['phone-b'].trail.length, 1);
});

test('older queued fix for the same device is rejected and cannot regress work to home', () => {
  const s = load();
  assert.equal(s.handleLoc({ lat: 30, lng: 40, dev: 'phone-a', t: 1700000003, addr: 'work' }, 1700000003000), true);
  const before = JSON.stringify(s.locState['phone-a']);
  assert.equal(s.handleLoc({ lat: 10, lng: 20, dev: 'phone-a', t: 1700000002, addr: 'home' }, 1700000003100), false);
  assert.equal(JSON.stringify(s.locState['phone-a']), before);
  assert.equal(s.locState['phone-a'].addr, 'work');
  assert.equal(s.locState['phone-a'].t, 1700000003000);
});

test('stale snapshot/backfill is presented as last known location, never current', () => {
  const s = load();
  const fixedAt = 1700000000;
  s.handleLoc({ lat: 30, lng: 40, dev: 'phone-a', t: fixedAt, addr: 'work' }, fixedAt * 1000);
  s.renderWhere(fixedAt * 1000 + 61000);
  assert.match(s.__where.textContent, /LAST KNOWN LOCATION/);
  assert.doesNotMatch(s.__where.textContent, /· current/);
  s.renderWhere(fixedAt * 1000 + 10000);
  assert.match(s.__where.textContent, /· current/);
  s.state.sel = 'phone-a';
  s.renderWhere(fixedAt * 1000 + 61000);
  assert.match(s.__where.textContent, /phone-a/);
  assert.match(s.__where.textContent, /LAST KNOWN LOCATION/);
});

test('late reverse-geocode for an older home coordinate cannot label newer work fix', async () => {
  const s = load();
  s.handleLoc({ lat: 10, lng: 20, dev: 'phone-a', t: 1700000000 }, 1700000000000);
  assert.equal(s.__queue.length, 1);
  s.__queue.shift()();
  assert.equal(s.__fetchCalls.length, 1);
  const homeReq = s.__fetchCalls[0];

  s.handleLoc({ lat: 30, lng: 40, dev: 'phone-a', t: 1700000002 }, 1700000002000);
  assert.equal(s.__queue.length, 1);
  s.__queue.shift()();
  assert.equal(s.__fetchCalls.length, 2);
  const workReq = s.__fetchCalls[1];

  homeReq.resolve({ json: () => Promise.resolve({ display_name: 'Home' }) });
  await new Promise(r => setImmediate(r));
  assert.notEqual(s.locState['phone-a'].addr, 'Home');

  workReq.resolve({ json: () => Promise.resolve({ display_name: 'Work' }) });
  await new Promise(r => setImmediate(r));
  assert.equal(s.locState['phone-a'].addr, 'Work');
  s.renderWhere(1700000003000);
  assert.match(s.__where.textContent, /Work/);
  assert.doesNotMatch(s.__where.textContent, /Home/);
});

test('geocode cache is keyed by coordinate and validated against current fix', async () => {
  const s = load({ addrcache: { '10.0000,20.0000': 'Cached Home' } });
  s.handleLoc({ lat: 10, lng: 20, dev: 'phone-a', t: 1700000000 }, 1700000000000);
  assert.equal(s.locState['phone-a'].addr, 'Cached Home');
  s.handleLoc({ lat: 30, lng: 40, dev: 'phone-a', t: 1700000002 }, 1700000002000);
  assert.notEqual(s.locState['phone-a'].addr, 'Cached Home');
  s.renderWhere(1700000003000);
  assert.doesNotMatch(s.__where.textContent, /Cached Home/);
});

test('explicit Locate/Refresh diagnostics and one-shot cadence restoration are wired', () => {
  assert.match(core, /LocationOneShotCore/);
  assert.match(core, /func refreshLocationFix\(\)[\s\S]*RefreshCore\.shouldRequestFix[\s\S]*location\.requestLocation\(\)/);
  assert.match(core, /func locateNow\(\)[\s\S]*locationPrecheckReason\(\)/);
  assert.match(core, /reportLocationDiagnostic\(/);
  assert.match(core, /type": "locationDiagnostic"/);
  assert.match(core, /location\.desiredAccuracy = locationOneShot\.accuracy/);
  assert.match(core, /location\.desiredAccuracy = locationBaseAccuracy/);
  assert.match(core, /location\.distanceFilter = locationBaseDistanceFilter/);
  assert.match(core, /LocationDiagnostic\.timeoutReason\(lowPower:/);
  assert.match(core, /!\(Sock\.shared\.isUp \|\| Mqtt\.shared\.isReady\)/);
  assert.doesNotMatch(core, /asyncAfter\(deadline: \.now\(\) \+ 60\).*desiredAccuracy/);
  for (const reason of ['location disabled', 'permission not Always', 'precise location off', 'low power/background suspension', 'offline', 'timeout']) {
    assert.ok(transport.includes(reason), 'diagnostic reason present: ' + reason);
  }
  assert.match(html, /locationDiagnostic/);
  assert.match(html, /LAST KNOWN LOCATION/);
});

test('backlog fix older than 120s is accepted into trail without moving live marker', () => {
  const s = load();
  const liveAt = 1700000000000;
  assert.equal(s.handleLoc({ lat: 30, lng: 40, dev: 'phone-a', t: 1700000000, addr: 'work' }, liveAt), true);
  const oldSec = 1699999000;
  assert.equal(s.handleLoc({ lat: 10, lng: 20, dev: 'phone-a', t: oldSec, addr: 'home' }, liveAt + 1000), true);
  const fix = s.locState['phone-a'];
  assert.equal(fix.lat, 30);
  assert.equal(fix.lng, 40);
  assert.equal(fix.t, liveAt);
  assert.equal(fix.trail.length, 2);
  assert.ok(fix.trail.some(p => p[0] === 10 && p[1] === 20 && p[2] === oldSec * 1000));
  assert.equal(fix.lastBacklogAt, oldSec * 1000);
});

test('out-of-order recent live fix is still rejected', () => {
  const s = load();
  assert.equal(s.handleLoc({ lat: 30, lng: 40, dev: 'phone-a', t: 1700000003, addr: 'work' }, 1700000003000), true);
  const before = JSON.stringify(s.locState['phone-a']);
  assert.equal(s.handleLoc({ lat: 10, lng: 20, dev: 'phone-a', t: 1700000001, addr: 'home' }, 1700000003100), false);
  assert.equal(JSON.stringify(s.locState['phone-a']), before);
});

test('queued prefix renders on a fix older than its receive time', () => {
  const s = load();
  assert.equal(s.handleLoc({ lat: 10, lng: 20, dev: 'phone-a', t: 1600000000, addr: 'old' }, 1700000000000), true);
  s.renderWhere(1700000000000);
  assert.match(s.__where.textContent, /^queued /);
});
