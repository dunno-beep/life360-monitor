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

test('snapshot clips merge chronologically, dedupe, and keep local history', () => {
  const local = [
    { t: 1000, name: 'local-only', session: 's0', url: '/clips/local-only.wav?t=v', seconds: 1 },
    { t: 3000, name: 'newest', session: '-', url: '/clips/newest.wav?t=v', seconds: 2 }
  ];
  const s = load({
    state: { clips: local, alerts: [], log: [], shots: [] },
    trim() { if (s.state.clips.length > 500) s.state.clips.length = 500; }
  });
  s.persistCount = 0;
  s.persist = () => { s.persistCount += 1; };
  s.renderCount = 0;
  s.renderClips = () => { s.renderCount += 1; };

  s.mergeClips([
    { at: 2000, name: 'middle', session: 's1', seconds: 4, url: '/clips/middle.wav?t=v' },
    { at: 1000, name: 'local-only', session: 's0', seconds: 9 },
    { at: 1000, name: 'local-only', session: 's0', seconds: 9 }
  ]);

  assert.deepEqual(Array.from(s.state.clips.map(c => c.name)), ['newest', 'middle', 'local-only']);
  assert.equal(s.state.clips.length, 3);
  const localClip = s.state.clips.find(c => c.name === 'local-only');
  assert.equal(localClip.seconds, 9);
  assert.equal(localClip.url, '/clips/local-only.wav?t=v');
  assert.equal(localClip.session, 's0');
  assert.equal(s.persistCount, 1);
  assert.equal(s.renderCount, 1);
});

test('clip alerts match only the exact session, never timestamp proximity', () => {
  const s = load();
  s.state.clips = [
    { t: 10000, name: 'a1', session: 's1' },
    { t: 10001, name: 'a2', session: 's1' },
    { t: 10002, name: 'b1', session: 's2' }
  ];
  assert.deepEqual(Array.from(s.clipsForAlert({ t: 10001, session: 's1' }).map(c => c.name)), ['a1', 'a2']);
  assert.deepEqual(Array.from(s.clipsForAlert({ t: 10001, session: 's2' }).map(c => c.name)), ['b1']);
  assert.equal(s.clipsForAlert({ t: 10001, session: '-' }).length, 0);
  assert.equal(s.clipsForAlert({ t: 10001 }).length, 0);
  assert.equal(s.clipsForAlert({ t: 10001, session: 'missing' }).length, 0);
});

test('microphone state shows live, waiting for audio, and stopped', () => {
  const timers = [];
  const s = load({
    setTimeout(fn) { timers.push(fn); return timers.length; },
    clearTimeout() {}
  });
  const statuses = [];
  s.setStatus = (x) => statuses.push(x);
  s.paintListen = () => {};
  s.document.getElementById = () => ({ textContent: '' });

  s.setMicState(true);
  assert.equal(statuses.at(-1), 'Mic live - Waiting for audio');
  s.noteAudio();
  assert.equal(statuses.at(-1), 'Mic live');
  s.setMicState(false);
  assert.equal(statuses.at(-1), 'Mic stopped');
  s.setMicState(false, 'permission denied');
  assert.equal(statuses.at(-1), 'Mic stopped - permission denied');
});

test('PCM playback uses the 16 kHz capture rate, resumes audio, and reports errors', async () => {
  class FakeAC {
    constructor(opts) {
      this.state = 'suspended';
      this.sampleRate = (opts && opts.sampleRate) || 48000;
      this.currentTime = 0;
      this.destination = {};
      this.resumeCalls = 0;
      this.sources = [];
      this.buffer = null;
    }
    resume() { this.resumeCalls += 1; this.state = 'running'; return Promise.resolve(); }
    createBuffer(ch, len, rate) {
      this.buffer = { ch, len, rate };
      return { duration: len / rate, getChannelData() { return new Float32Array(len); } };
    }
    createBufferSource() {
      const self = this;
      const src = { buffer: null, connect() {}, start(t) { self.startedAt = t; } };
      this.sources.push(src);
      return src;
    }
  }
  const s = load();
  s.window.AudioContext = FakeAC;
  s.noteAudio = () => { s.audioSeen = true; };
  s.playPcm(new Int16Array([100, -100, 200]));
  await new Promise(r => setImmediate(r));

  assert.equal(s.ac.buffer.rate, 16000);
  assert.equal(s.ac.buffer.len, 3);
  assert.equal(s.ac.resumeCalls, 1);
  assert.equal(s.audioSeen, true);
  assert.equal(s.ac.sources.length, 1);
  assert.equal(s.audioBlocked, false);

  const statuses = [];
  s.sandboxStatus = statuses;
  const s2 = load();
  s2.window.AudioContext = class extends FakeAC {
    resume() { return Promise.reject(new Error('not allowed')); }
  };
  const st2 = [];
  s2.setStatus = (x) => st2.push(x);
  s2.playPcm(new Int16Array([1, 2]));
  await new Promise(r => setImmediate(r));
  assert.ok(st2.at(-1).startsWith('Audio blocked - tap Audio ON:'), st2.at(-1));
  assert.equal(s2.ac.sources.length, 0);
  assert.equal(s2.audioBlocked, true);

  const s3 = load();
  s3.window.AudioContext = class extends FakeAC {
    createBuffer() { throw new Error('bad rate'); }
  };
  const st3 = [];
  s3.setStatus = (x) => st3.push(x);
  s3.playPcm(new Int16Array([1, 2]));
  await new Promise(r => setImmediate(r));
  assert.equal(st3.at(-1), 'Audio playback error: bad rate');
  assert.equal(s3.audioBlocked, true);
});

test('clip sources use WAV data and resolve relay-relative URLs', () => {
  const s = load();
  assert.equal(s.clipSrc({ b64: 'abc' }), 'data:audio/wav;base64,abc');
  assert.equal(s.clipSrc({ url: '/clips/a.wav?t=v' }), '/clips/a.wav?t=v');
  s.location.protocol = 'file:';
  assert.equal(s.clipSrc({ url: '/clips/a.wav?t=v' }), 'http://127.0.0.1:8080/clips/a.wav?t=v');
});


test('binary frames decode tagged PCM, tagged JPEG, and untagged PCM', () => {
  const s = load();
  const pcm = Uint8Array.from([0, 4, 0, 8]);
  const d1 = s.decodeBinary(pcm);
  assert.equal(d1.jpeg, undefined);
  assert.deepEqual(Array.from(d1.pcm), [4, 0, 8]);

  const jpeg = Uint8Array.from([1, 0xff, 0xd8, 0xff]);
  const d2 = s.decodeBinary(jpeg);
  assert.deepEqual(Array.from(d2.jpeg), [0xff, 0xd8, 0xff]);

  const raw = Uint8Array.from([2, 0, 3, 0]);
  const d3 = s.decodeBinary(raw);
  assert.equal(d3.jpeg, undefined);
  assert.deepEqual(Array.from(d3.pcm), [2, 0, 3, 0]);
});


test('dashboard settings snapshot and toggles stay in sync without pushing stale values', () => {
  const storage = new Map();
  const attrs = { checked: false };
  const inputs = [
    { dataset: { k: 'mic' }, checked: false },
    { dataset: { k: 'camera' }, checked: true },
    { dataset: { k: 'clipCapture' }, checked: false }
  ];
  const els = {
    micMode: { value: 'voiceTrigger' },
    capMb: { value: '500' },
    retDays: { value: '7' },
    relayHost: { value: '' }
  };
  const s = load({
    document: {
      getElementById(id) { return els[id] || null; },
      querySelectorAll(sel) { return sel === '#toggles input' ? inputs : []; }
    },
    lsGet(k, d) { try { const v = storage.get(k); return v === undefined ? d : JSON.parse(v); } catch { return d; } },
    lsSet(k, v) { storage.set(k, JSON.stringify(v)); },
    window: {}
  });
  s.window.applyRemoteKeywords = (list) => { s.kwApplied = list; };
  s.window.applyRemoteFences = (list) => { s.gfApplied = list; };
  s.applySettings({
    type: 'settings',
    values: { mic: true, camera: false },
    micMode: 'always',
    keywords: ['secret', 'otp'],
    geofences: [{ name: 'home', lat: 1, lng: 2, radius: 100 }],
    clipRetentionDays: 14,
    clipCapMB: 900,
    relayHost: '100.64.1.2'
  });
  assert.equal(inputs[0].checked, true);
  assert.equal(inputs[1].checked, false);
  assert.equal(inputs[2].checked, false);
  assert.equal(els.micMode.value, 'always');
  assert.equal(els.retDays.value, 14);
  assert.equal(els.capMb.value, 900);
  assert.equal(els.relayHost.value, '100.64.1.2');
  assert.deepEqual(Array.from(s.kwApplied), ['secret', 'otp']);
  assert.equal(s.gfApplied.length, 1);
  assert.deepEqual(JSON.parse(storage.get('l360.toggles')), { mic: true, camera: false });
});

test('media error helper, session transitions, and WAV/PCM validation', () => {
  const s = load({
    document: { getElementById() { return null; } },
    setTimeout() { return 1; },
    clearTimeout() {}
  });
  const statuses = [];
  s.setStatus = (x) => statuses.push(x);
  assert.equal(s.mediaErrorMessage({ reason: 'invalid or empty JPEG' }), 'Media rejected: invalid or empty JPEG');
  assert.equal(s.mediaErrorMessage({ media: 'photo' }), 'Media rejected: photo');
  assert.equal(s.mediaErrorMessage({}), 'Media rejected: invalid');

  s.applySession({ on: true, summary: '' });
  assert.equal(s.listening, true);
  assert.equal(statuses.at(-1), 'Mic live - Waiting for audio');
  s.applySession({ on: false, summary: 'permission denied' });
  assert.equal(s.listening, false);
  assert.equal(statuses.at(-1), 'Mic stopped - permission denied');

  // Valid nonempty WAV fixture and PCM conversion independently of DOM/Audio.
  const validWav = new Uint8Array(44 + 64);
  const dv = new DataView(validWav.buffer);
  const put = (o, t) => { for (let i = 0; i < t.length; i++) validWav[o + i] = t.charCodeAt(i); };
  put(0, 'RIFF'); dv.setUint32(4, 36 + 64, true); put(8, 'WAVE');
  put(12, 'fmt '); dv.setUint32(16, 16, true); dv.setUint16(20, 1, true); dv.setUint16(22, 1, true);
  dv.setUint32(24, 16000, true); dv.setUint32(28, 32000, true); dv.setUint16(32, 2, true); dv.setUint16(34, 16, true);
  put(36, 'data'); dv.setUint32(40, 64, true);
  assert.equal(s.validateWav(validWav).dataBytes, 64);
  const headerOnly = validWav.slice(0, 44);
  assert.equal(s.validateWav(headerOnly), null);
  assert.equal(s.validateWav(validWav.slice(0, 80)), null);
  assert.equal(s.validateWav(new Uint8Array(0)), null);
  const pcm = s.pcmBytes(Uint8Array.from([1, 0, 0xff, 0xff, 7]));
  assert.equal(pcm.length, 2);
  assert.equal(pcm[0], 1);
  assert.equal(pcm[1], -1);
  assert.equal(s.pcmBytes(Uint8Array.from([1])), null);
});

test('tagged binary base64 keeps every byte while legacy PCM trims odd bytes', () => {
  const s = load({ atob: globalThis.atob, btoa: globalThis.btoa });
  assert.deepEqual(Array.from(new Uint8Array(s.b64('AAEC', false))), [0, 1, 2]);
  assert.deepEqual(Array.from(new Uint8Array(s.b64('AAEC', true))), [0, 1]);
});

test('PCM without prior mic message still reports live audio and history merges dedupe', () => {
  const hi = { textContent: '' };
  const s = load({
    document: { getElementById(id) { return id === 'hi' ? hi : null; } },
    setTimeout() { return 1; },
    clearTimeout() {}
  });
  const statuses = [];
  s.setStatus = (x) => statuses.push(x);
  s.noteAudio();
  assert.equal(s.micOn, true);
  assert.equal(s.micHeard, true);
  assert.equal(hi.textContent, 'Mic live');
  assert.equal(statuses.at(-1), 'Mic live');

  const row = { t: 10, type: 'loc', title: 'fix' };
  assert.equal(s.mergeHistRows([row, row]).length, 1);
  assert.equal(s.mergeHistRows([row]).length, 0);
  assert.equal(s.histRows.length, 1);
});

test('diagnostics normalize object rows and legacy JSON-string rows', () => {
  const s = load();
  const rows = s.normalizeDiagRows([
    { at: 100, line: 'object line' },
    JSON.stringify({ at: 200, line: 'android string line' }),
    'plain text line'
  ]);
  assert.equal(rows.length, 3);
  assert.deepEqual(rows.map(r => r.line), ['object line', 'android string line', 'plain text line']);
  assert.equal(rows[1].at, 200);
});

test('replaying the same snapshot does not grow the log', () => {
  const s = load();
  const snap = { type: 'snapshot', dev: 'd1', keys: ['a', 'b', 'c'] };
  assert.equal(s.appendKeys(snap, 1000), 3);
  assert.equal(s.appendKeys(snap, 2000), 0);
  assert.equal(s.state.log.length, 3);
});

test('log rows are tagged with a kind and keystrokes are key', () => {
  const s = load();
  assert.equal(s.logKind({ type: 'keys' }), 'key');
  assert.equal(s.logKind({ type: 'battery' }), 'battery');
  assert.equal(s.logKind({ type: 'boot' }), 'boot');
  assert.equal(s.logKind({}), 'event');
});

test('ages format as seconds, minutes, hours and days', () => {
  const s = load();
  assert.equal(s.ageLabel(5), '5s ago');
  assert.equal(s.ageLabel(90), '90s ago');
  assert.equal(s.ageLabel(91), '1m ago');
  assert.equal(s.ageLabel(3600), '1h ago');
  assert.equal(s.ageLabel(90000), '1d ago');
});

test('device status notes render for offline devices', () => {
  const s = load();
  assert.equal(s.statusNote({ type: 'status', online: false, note: 'device asleep' }), 'no device connected - device asleep');
  assert.equal(s.statusNote({ type: 'status', online: false }), 'no device connected');
  assert.equal(s.statusNote({ type: 'status', online: true }), 'device connected');
  assert.equal(s.statusNote({ type: 'alert' }), null);
});

test('a throwing handler is caught and surfaced instead of dropping the frame', () => {
  const s = load();
  const errs = [];
  assert.equal(s.safeHandle(() => { throw new Error('bad lat'); }, { type: 'loc' }, (m) => errs.push(m)), false);
  assert.deepEqual(errs, ['bad lat']);
  assert.equal(s.safeHandle(() => 1, {}, (m) => errs.push(m)), true);
});

test('coordinate keys survive string and null input', () => {
  const s = load();
  assert.equal(s.coordKey('40.123456', '-105.98765'), '40.1235,-105.9877');
  assert.equal(s.coordKey(1, 2), '1.0000,2.0000');
  assert.equal(s.coordKey('x', undefined), null);
});

test('a boot frame yields exactly one log line', () => {
  const s = load();
  assert.equal(s.bootLine({ uptime: 12, rebooted: true }), 'boot uptime=12s  REBOOTED');
  assert.equal(s.bootLine({ uptime: 3 }), 'boot uptime=3s');
  assert.equal(s.bootLines([{ type: 'boot', uptime: 9 }]).length, 1);
});

test('history rows render newest first', () => {
  const s = load();
  const rows = [{ t: 1 }, { t: 3 }, { t: 2 }];
  assert.deepEqual(Array.from(s.histNewestFirst(rows).map(r => r.t)), [3, 2, 1]);
  assert.deepEqual(rows.map(r => r.t), [1, 3, 2]);
});

test('destructive actions require confirmation text', () => {
  const s = load();
  assert.ok(s.confirmText('clear').length > 0);
  assert.ok(s.confirmText('place').length > 0);
  assert.ok(s.confirmText('keyword').length > 0);
  assert.equal(s.confirmText('unknown'), null);
});

test('keylog preserves emoji and hashes UTF-8 bytes', () => {
  const s = load();
  const fixture = 'a👨‍👩‍👧‍👦b🇺🇸c👍🏽dé';
  s.addLog([fixture], 'd1', { type: 'keys', at: 1000 });
  assert.equal(s.state.log[0].text, fixture);
  assert.equal(s.logKey(fixture), s.logKey(fixture));
  assert.notEqual(s.logKey(fixture), s.logKey('a👨‍👩‍👧‍👦b🇺🇸c👍🏽d'));
  assert.equal(s.appendKeys({ type: 'snapshot', dev: 'd1', keys: [fixture] }, 2000), 1);
  assert.equal(s.appendKeys({ type: 'snapshot', dev: 'd1', keys: [fixture] }, 3000), 0);
});

test('long emoji truncation/fixture remains valid UTF-8 without lone surrogates', () => {
  const s = load();
  const long = '👨‍👩‍👧‍👦'.repeat(200);
  s.addLog([long], 'd1', { type: 'keys', at: 1000 });
  const got = s.state.log[0].text;
  assert.ok(!/[\uD800-\uDBFF](?![\uDC00-\uDFFF])|(?:^|[^\uD800-\uDBFF])[\uDC00-\uDFFF]/.test(got));
  assert.ok(Array.from(got).length <= Array.from(long).length);
});

test('relay status derives from socket readiness and last status', () => {
  const s = load();
  assert.equal(s.relayStateFrom(1, 'up'), 'connected');
  assert.equal(s.relayStateFrom(1, 'connected'), 'connected');
  assert.equal(s.relayStateFrom(3, 'up'), 'down');
  assert.equal(s.relayStateFrom(1, ''), 'connecting');
  assert.equal(s.relayStateFrom(0, ''), 'down');
  const values = [s.relayStateFrom(0, ''), s.relayStateFrom(1, ''), s.relayStateFrom(1, 'up'), s.relayStateFrom(3, 'up')];
  assert.ok(values.every(v => v !== 'unknown'));
});

test('where line stale and no-fix boundaries', () => {
  const s = load();
  assert.equal(s.stale(60), false);
  assert.equal(s.stale(61), true);
  assert.equal(s.noFix(600), false);
  assert.equal(s.noFix(601), true);
});

test('mic state machine covers sent acked live timeout and denied', () => {
  const s = load();
  let st = s.micNext({}, 'send', 0);
  assert.equal(st.phase, 'sent');
  st = s.micNext(st, { type: 'ack', id: st.id }, 100);
  assert.equal(st.phase, 'acked');
  st = s.micNext(st, 'live', 200);
  assert.equal(st.phase, 'live');
  const sent = s.micNext({}, { type: 'send', id: 'mic-1' }, 0);
  assert.equal(s.micNext(sent, 'timeout', 9999).phase, 'sent');
  assert.equal(s.micNext(sent, 'timeout', 10000).phase, 'timeout');
  const denied = s.micNext(sent, { type: 'denied', reason: 'permission denied' }, 100);
  assert.equal(denied.phase, 'denied');
  assert.notEqual(denied.phase, s.micNext(sent, 'timeout', 10000).phase);
  assert.match(s.micLabel(denied), /permission denied/);
  assert.notEqual(s.micLabel(denied), s.micLabel(s.micNext(sent, 'timeout', 10000)));
});

test('saveResult renders Downloads success and error string', () => {
  const s = load();
  assert.equal(s.saveResult(true, 'ignored'), 'saved to Downloads');
  assert.equal(s.saveResult(false, 'EACCES: permission denied'), 'EACCES: permission denied');
  assert.equal(s.saveResult(false, ''), 'save failed');
});


test('refresh asks relay snapshot and device sync, reports truthful results, and blocks duplicate taps', () => {
  const s = load();
  const out = s.refreshOutgoing('r1');
  assert.deepEqual(Array.from(out.map(x => x.type)), ['snapshotRequest', 'cmd']);
  assert.equal(out[0].id, 'r1');
  assert.equal(out[1].cmd, 'syncNow');
  assert.equal(out[1].id, 'r1');

  assert.equal(s.refreshBegin(1000, 'r1').active, true);
  assert.equal(s.refreshBegin(1001, 'r2'), null, 'second tap while active is ignored');
  assert.equal(s.refreshOnSnapshot({ type: 'snapshot', refreshId: 'r1', online: true }, 1100), null);
  assert.equal(s.refreshState.active, true, 'receiving snapshot alone does not claim success');
  assert.equal(s.refreshOnSync({ type: 'sync', requestId: 'r1', ok: true }, 1200), 'No new data');
  assert.equal(s.refreshState.active, false);

  assert.equal(s.refreshBegin(2000, 'r2').id, 'r2');
  s.appendKeys({ type: 'snapshot', dev: 'd1', at: 0, keys: ['new-key'] }, 2005);
  assert.equal(s.refreshState.changed, true);
  assert.equal(s.refreshOnSnapshot({ type: 'snapshot', refreshId: 'r2', online: true }, 2100), null);
  assert.equal(s.refreshOnSync({ type: 'sync', requestId: 'r2', ok: true }, 2200), 'Refreshed');
});

test('refresh offline, unauthorized, error and timeout paths keep existing data and release the lock', () => {
  const original = {
    clips: [{ t: 3000, name: 'keep.wav', session: 's1', seconds: 4 }],
    alerts: [{ t: 3000, text: 'keep alert', d: 'd1' }],
    log: [{ t: 3000, text: 'keep 😀', d: 'd1', kind: 'key', key: 'k' }],
    shots: [{ t: 3000, b64: 'AA==', d: 'd1' }]
  };
  const before = JSON.stringify(original);
  const s = load({ state: original });
  assert.equal(s.refreshBegin(1000, 'off').active, true);
  assert.equal(s.refreshOnSnapshot({ type: 'snapshot', refreshId: 'off', online: false }, 1010),
    'Device offline — showing last data');
  assert.equal(JSON.stringify(s.state), before);
  assert.equal(s.refreshState.active, false);
  assert.ok(s.refreshBegin(1100, 'after-offline'), 'later tap allowed after offline result');

  assert.equal(s.refreshOnStatus({ type: 'status', online: false, note: 'bad token' }, 1110),
    'Refresh failed — unauthorized');
  assert.equal(JSON.stringify(s.state), before);

  s.refreshBegin(2000, 'err');
  assert.equal(s.refreshOnSnapshot({ type: 'snapshot', refreshId: 'err', online: true }, 2010), null);
  assert.equal(s.refreshOnSync({ type: 'sync', requestId: 'err', ok: false, error: 'denied' }, 2020),
    'Refresh failed — denied');
  assert.equal(JSON.stringify(s.state), before);

  s.refreshBegin(3000, 'slow');
  assert.equal(s.refreshTimeout(3000 + 11999), null);
  assert.equal(s.refreshTimeout(3000 + 12000), 'Refresh timed out — showing last data');
  assert.equal(s.refreshState.active, false);
  assert.ok(s.refreshBegin(3000 + 12001, 'later'), 'later tap allowed after timeout');
});

test('refresh dedupes Unicode keylog, clips and history while preserving old rows and newest-first order', () => {
  const s = load({
    state: {
      clips: [{ t: 1000, name: 'old.wav', session: 's0', seconds: 2, url: '/clips/old.wav?t=v' }],
      alerts: [],
      log: [{ t: 900, text: 'already 😀', d: 'd1', kind: 'key', key: 'snapshot-key' }],
      shots: []
    }
  });
  s.state.log[0].key = s.logKey('already 😀', 'd1', 0);
  assert.equal(s.refreshBegin(1000, 'dedupe').active, true);
  assert.equal(s.appendKeys({ type: 'snapshot', dev: 'd1', keys: ['already 😀', 'fresh 🚀'] }, 1005), 1);
  assert.equal(s.state.log.filter(x => x.text === 'already 😀').length, 1);
  assert.equal(s.state.log.filter(x => x.text === 'fresh 🚀').length, 1);
  assert.equal(s.state.log[0].text, 'already 😀', 'old keylog row stays first');
  assert.equal(s.refreshState.changed, true);

  const added = s.mergeHistRows([
    { t: 100, type: 'a' },
    { t: 300, type: 'c' },
    { t: 200, type: 'b' },
    { t: 200, type: 'b' }
  ]);
  assert.equal(added.length, 3);
  assert.deepEqual(Array.from(s.histRows.map(r => r.t)), [300, 200, 100]);
  assert.equal(s.mergeHistRows([{ t: 100, type: 'a' }]).length, 0);

  s.mergeClips([
    { at: 1000, name: 'old.wav', session: 's0', seconds: 9, url: '/clips/old.wav?t=v' },
    { at: 2000, name: 'new.wav', session: 's1', seconds: 3, url: '/clips/new.wav?t=v' },
    { at: 2000, name: 'new.wav', session: 's1', seconds: 3, url: '/clips/new.wav?t=v' }
  ]);
  assert.deepEqual(Array.from(s.state.clips.map(c => c.name)), ['new.wav', 'old.wav']);
  assert.equal(s.state.clips.find(c => c.name === 'old.wav').seconds, 9);
  assert.equal(s.state.clips.find(c => c.name === 'old.wav').session, 's0');
  assert.equal(s.alertInsertIndex([{ t: 300 }, { t: 100 }], 200), 1);
});

test('location freshness helpers keep current fix and reject stale snapshots', () => {
  const s = load();
  assert.equal(s.locationTimeMs({ t: 1700000000 }), 1700000000000);
  assert.equal(s.locationTimeMs({ at: 1700000000 }), 1700000000000);
  const current = { lat: 40, lng: -105, dev: 'd1', t: 2000 };
  assert.equal(s.locationAccept(current, { lat: 40, lng: -105, dev: 'd1', t: 1000 }), false, 'older snapshot rejected');
  assert.equal(s.locationAccept(current, { lat: 40, lng: -105, dev: 'd1', t: 2000 }), false, 'same fix deduped');
  assert.equal(s.locationAccept(current, { lat: 40, lng: -105, dev: 'd1', t: 3000 }), true, 'newer fix accepted');
  assert.equal(s.locationAccept(current, { lat: 41, lng: -105, dev: 'd1', t: 2000 }), true, 'moved same-time fix accepted');
});


test('ordinary keylog rows render by default newest first with keyword rows and retries deduped', () => {
  const s = load();
  assert.equal(s.addLog(['ordinary first line'], 'd1', { type: 'keys', at: 1000, lineIds: ['k-ordinary'] }), 1);
  assert.equal(s.addLog(['keyword password line'], 'd1', { type: 'keys', at: 1000, lineIds: ['k-keyword'] }), 1);
  assert.equal(s.addLog(['emoji 😀\nsecond line'], 'd1', { type: 'keys', at: 1000, lineIds: ['k-emoji'] }), 1);
  let rows = Array.from(s.keylogEntries(s.state.log, {}));
  assert.deepEqual(rows.map(r => r.text), ['emoji 😀\nsecond line', 'keyword password line', 'ordinary first line']);
  assert.ok(rows.every(r => r.kind === 'key'));
  assert.equal(s.addLog(['ordinary first line'], 'd1', { type: 'keys', at: 1000, lineIds: ['k-ordinary'] }), 0, 'retry deduped by line id');
  assert.equal(Array.from(s.keylogEntries(s.state.log, { q: 'ordinary' })).length, 1);
  assert.equal(Array.from(s.keylogEntries(s.state.log, { q: 'password' })).length, 1);

  assert.equal(s.addLog(['same edit text'], 'd1', { type: 'keys', at: 1000, lineIds: ['k-same-1'] }), 1);
  assert.equal(s.addLog(['same edit text'], 'd1', { type: 'keys', at: 1000, lineIds: ['k-same-2'] }), 1);
  assert.equal(s.addLog(['same edit text'], 'd1', { type: 'keys', at: 1000, lineIds: ['k-same-2'] }), 0);
  rows = Array.from(s.keylogEntries(s.state.log, {}));
  assert.equal(rows.filter(r => r.text === 'same edit text').length, 2, 'distinct edits with identical text are not collapsed');

  s.addLog(['hello'], 'd1', { type: 'keys', at: 1000, lineIds: ['k-sim-1'] });
  s.addLog(['hello!'], 'd1', { type: 'keys', at: 1000, lineIds: ['k-sim-2'] });
  rows = Array.from(s.keylogEntries(s.state.log, {}));
  assert.deepEqual(rows.slice(0, 2).map(r => r.text), ['hello!', 'hello']);
  s.addLog(['battery 50%'], 'd1', { type: 'battery', at: 1000 });
  assert.equal(Array.from(s.keylogEntries(s.state.log, {})).some(r => r.text === 'battery 50%'), false);
  assert.equal(Array.from(s.keylogEntries(s.state.log, { kind: '*' })).some(r => r.text === 'battery 50%'), true);
});

test('snapshot keylog uses keyIds for retry dedupe, newest-first display and live append order', () => {
  const s = load();
  const snap = {
    type: 'snapshot', dev: 'd1',
    keys: ['newest ordinary', 'middle password', 'oldest ordinary'],
    keyIds: ['snap-3', 'snap-2', 'snap-1']
  };
  assert.equal(s.appendKeys(snap, 1000), 3);
  let rows = Array.from(s.keylogEntries(s.state.log, {}));
  assert.deepEqual(rows.map(r => r.text), ['newest ordinary', 'middle password', 'oldest ordinary']);
  assert.deepEqual(rows.map(r => r.id), ['snap-3', 'snap-2', 'snap-1']);
  assert.equal(s.appendKeys(snap, 2000), 0, 'snapshot retry does not duplicate rows');
  s.addLog(['live after snapshot'], 'd1', { type: 'keys', at: 3000, lineIds: ['snap-4'] });
  rows = Array.from(s.keylogEntries(s.state.log, {}));
  assert.deepEqual(rows.map(r => r.text), ['live after snapshot', 'newest ordinary', 'middle password', 'oldest ordinary']);
  const dup = { type: 'snapshot', dev: 'd1', keys: ['same', 'same'], keyIds: ['distinct-a', 'distinct-b'] };
  const s2 = load();
  assert.equal(s2.appendKeys(dup, 1000), 2);
  assert.equal(Array.from(s2.keylogEntries(s2.state.log, {})).filter(r => r.text === 'same').length, 2);
  assert.equal(s2.appendKeys(dup, 2000), 0);
});


test('reconnect snapshot with more than 250 keylog entries replays without duplicates or reordering', () => {
  const chronological = [];
  const ids = [];
  for (let i = 0; i < 260; i++) {
    chronological.push('ordinary edit ' + String(i).padStart(3, '0'));
    ids.push('snap-bulk-' + i);
  }
  const snapshot = {
    type: 'snapshot', dev: 'd1',
    keys: chronological.slice().reverse(),
    keyIds: ids.slice().reverse()
  };
  const s = load();
  assert.equal(s.appendKeys(snapshot, 1000), 260);
  const first = Array.from(s.keylogEntries(s.state.log, {}));
  assert.equal(first.length, 260);
  assert.equal(first[0].text, 'ordinary edit 259');
  assert.equal(first[259].text, 'ordinary edit 000');
  assert.equal(s.appendKeys(snapshot, 2000), 0, 'replaying snapshot does not flood duplicates');
  s.addLog(['live edit after reconnect'], 'd1', { type: 'keys', at: 3000, lineIds: ['live-after'] });
  const rows = Array.from(s.keylogEntries(s.state.log, {}));
  assert.equal(rows.length, 261);
  assert.equal(rows[0].text, 'live edit after reconnect');
  assert.equal(rows[1].text, 'ordinary edit 259');
  assert.equal(rows[260].text, 'ordinary edit 000');
});


test('Refresh surfaces iOS location diagnostic reason instead of hiding it behind success text', () => {
  const s = load();
  assert.equal(s.refreshBegin(1000, 'rloc').active, true);
  assert.equal(s.refreshOnSnapshot({ type: 'snapshot', refreshId: 'rloc', online: true }, 1010), null);
  assert.equal(s.refreshOnLocationDiagnostic({ type: 'locationDiagnostic', label: 'Refresh', ok: false, reason: 'permission not Always' }, 1020), null);
  assert.equal(s.refreshOnSync({ type: 'sync', requestId: 'rloc', ok: true }, 1030), 'No new data — location: permission not Always');
});
