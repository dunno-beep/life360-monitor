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
  assert.equal(s.pcmFrames, 1);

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
  assert.equal(s2.pcmFrames, 1);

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

test('audio pcmFrames increments on inbound pcm even when muted and media errors hit errstrip', () => {
  assert.match(html, /attachAudioGesture\(\)/);
  assert.match(html, /document\.addEventListener\('pointerdown', audioGestureUnlock, true\)/);
  assert.match(html, /detachAudioGesture\(\)/);
  assert.match(html, /document\.removeEventListener\('pointerdown', audioGestureUnlock, true\)/);
  assert.match(html, /<button id="hi"/);
  assert.match(html, /#hi[^}]*audioToggle|hiBtn\.onclick/);
  assert.match(html, /if \(typeof showErrorStrip === 'function'\) showErrorStrip\(emsg\)/);
  assert.match(html, /healthBannerMessages/);
  assert.match(html, /cmd: 'openSettings'/);
  assert.match(html, /if \(m\.type === 'pcm'\) \{ pcmFrames \+= 1;/);
  const s = load();
  assert.equal(s.healthBannerMessages({ mic: 'Microphone denied - Settings > Privacy > Microphone', camera: 'Camera denied - Settings > Privacy > Camera' }).length, 2);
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
  assert.equal(s.bootLine({ uptime: 12, rebooted: true }), 'boot · uptime=12s · REBOOTED');
  assert.equal(s.bootLine({ uptime: 3 }), 'boot · uptime=3s');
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


test('ordinary keylog rows sort newest first by capture time and retries dedupe by id', () => {
  const s = load();
  assert.equal(s.addLog(['ordinary one'], 'd1', { type: 'keys', at: 1000, lineIds: ['k1'] }), 1);
  assert.equal(s.addLog(['ordinary two 😀'], 'd1', { type: 'keys', at: 2000, lineIds: ['k2'] }), 1);
  assert.equal(s.addLog(['ordinary one'], 'd1', { type: 'keys', at: 1000, lineIds: ['k1'] }), 0);
  const rows = Array.from(s.keylogSort(s.state.log)).filter(r => r.kind === 'key');
  assert.deepEqual(rows.map(r => r.text), ['ordinary two 😀', 'ordinary one']);
  assert.equal(rows.length, 2);
  assert.equal(s.addLog(['keyword password'], 'd1', { type: 'keys', at: 3000, lineIds: ['k3'] }), 1);
  assert.equal(Array.from(s.keylogSort(s.state.log))[0].text, 'keyword password');
});

test('two distinct edits with similar text and equal timestamps are not collapsed', () => {
  const s = load();
  s.addLog(['hello'], 'd1', { type: 'keys', at: 1000, lineIds: ['same-1'] });
  s.addLog(['hello!'], 'd1', { type: 'keys', at: 1000, lineIds: ['same-2'] });
  s.addLog(['hello!'], 'd1', { type: 'keys', at: 1000, lineIds: ['same-2'] });
  const rows = Array.from(s.keylogSort(s.state.log));
  assert.equal(rows.length, 2);
  assert.deepEqual(rows.map(r => r.text), ['hello!', 'hello']);
});


test('snapshot keyAts and keyIds restore chronology without duplicate rows', () => {
  const s = load();
  const snap = {
    type: 'snapshot', dev: 'd1',
    keys: ['newest', 'middle', 'oldest'],
    keyIds: ['snap-3', 'snap-2', 'snap-1'],
    keyAts: [1700000003000, 1700000002000, 1700000001000],
    keySessions: ['s3', 's2', 's1']
  };
  assert.equal(s.appendKeys(snap, 999999999999), 3);
  const rows = Array.from(s.keylogSort(s.state.log));
  assert.deepEqual(rows.map(r => r.text), ['newest', 'middle', 'oldest']);
  assert.deepEqual(rows.map(r => r.t), [1700000003000, 1700000002000, 1700000001000]);
  assert.deepEqual(rows.map(r => r.session), ['s3', 's2', 's1']);
  assert.equal(s.appendKeys(snap, 1), 0, 'snapshot retry does not duplicate');
});


test('dashboard keylog boot shows local HH:MM with uptime secondary', () => {
  const s = load();
  const ms = new Date(2026, 11, 21, 10, 42, 0).getTime();
  assert.equal(s.wallClockHHMM(ms), '10:42');
  assert.equal(s.wallClockHHMM(ms).length, 5);
  assert.equal(s.keylogNewestLine({ t: ms, text: 'boot uptime=130650s' }), '10:42 boot · uptime=130650s');
  assert.equal(s.displayKeylogText('boot uptime=130650s'), 'boot · uptime=130650s');
  assert.equal(s.keylogNewestLine({ t: ms, text: 'ordinary text' }), '10:42 ordinary text');
});

test('dashboard stale badge names subject and age and disappears when fresh', () => {
  const s = load();
  assert.equal(s.frameStatus(1000), 'camera no data');
  s.noteReceivedFrame(1_000_000);
  assert.equal(s.frameStatus(1_000_000 + 60_000), '', 'fresh frame has no stale badge');
  assert.equal(s.frameStatus(1_000_000 + 36 * 60_000), 'camera stale — 36m');
  assert.equal(s.frameStatus(1_000_000 + 15 * 60_000), 'camera stale — 15m');
});

test('dashboard audio button does not say OFF while live stream toggle is on', () => {
  const s = load();
  assert.equal(s.audioButtonLabel(false, false, false, true), 'Audio ON - waiting for device');
  assert.equal(s.audioButtonLabel(false, true, false, true), 'Audio ON - waiting for audio');
  assert.equal(s.audioButtonLabel(true, true, true, true), 'Audio ON - tap to stop');
  assert.equal(s.audioButtonLabel(false, true, false, false), 'Audio ON - waiting for audio');
  assert.equal(s.audioButtonLabel(false, false, false, false), 'Audio OFF - tap to start');
});

test('dashboard relay host shows real bound address or unset, never fake placeholder', () => {
  const s = load();
  assert.equal(s.relayHostDisplay('', '100.64.1.2', true), '100.64.1.2');
  assert.equal(s.relayHostDisplay('100.10.20.30', '127.0.0.1', true), '100.10.20.30');
  assert.equal(s.relayHostDisplay('', '', true), 'unset');
  assert.equal(s.relayHostDisplay('', '127.0.0.1', false), 'unset');
  assert.equal(s.relayHostDisplay('   ', '', false), 'unset');
  assert.doesNotMatch(html, /100\.x\.y\.z/);
  assert.match(html, /id="relayHost"[^>]*placeholder="unset"/);
});

test('dashboard toggle status spells out health and schedule, and update log carries comparison', () => {
  const s = load();
  assert.equal(s.settingSentStatus('health', 'Health data', false), 'sent Health data = off');
  assert.equal(s.settingSentStatus('schedule', 'Scheduling', false), 'sent Scheduling = off');
  assert.equal(s.updateLogText('Update 200 available — installed 198, offered 200, comparison offered > installed'),
    'update: Update 200 available — installed 198, offered 200, comparison offered > installed');
  assert.match(html, /setStatus\(settingSentStatus\(p\[0\], p\[1\]/);
  assert.match(html, /addLog\(updateLogText\(s\)\)/);
});


test('update banner logging includes installed version, offered version, and comparison', () => {
  const ios = fs.readFileSync(new URL('../iphone/Updater.swift', import.meta.url), 'utf8');
  const transport = fs.readFileSync(new URL('../iphone/TransportCore.swift', import.meta.url), 'utf8');
  const android = fs.readFileSync(new URL('../android/app/src/main/java/com/you/life360monitor/Updater.kt', import.meta.url), 'utf8');
  assert.match(transport, /enum UpdateBanner/);
  assert.match(ios, /UpdateBanner\.text\(installed: build, offered: remote\)/);
  assert.match(android, /fun updateBannerText\(installed: Int, offered: Int\)/);
  assert.match(android, /updateBannerText\(mine, remote\)/);
  assert.match(html, /addLog\(updateLogText\(s\)\)/);
});


test('audio state changes emit one logcat-captured diagnostic line', () => {
  const s = load();
  assert.match(s.audioDiagText('button', { label: 'Audio ON - tap to stop', listening: true, micOn: true, liveStream: true }),
    /^audio button /);
  assert.match(s.audioDiagText('button', { label: 'Audio OFF - tap to start', listening: false, micOn: false, liveStream: false }),
    /Audio OFF - tap to start/);
  const main = fs.readFileSync(new URL('../android/app/src/main/java/com/you/life360monitor/MainActivity.kt', import.meta.url), 'utf8');
  assert.match(main, /Log\.i\("AudioState", msg\)/);
  assert.match(html, /audioDiag\('button'/);
});


test('clip rows expose one-tap Play and Save with speaker playback and route restore', () => {
  const s = load();
  assert.equal(s.reconnectDelay(0), 1000);
  assert.equal(s.reconnectDelay(1), 2000);
  assert.equal(s.reconnectDelay(2), 4000);
  assert.equal(s.reconnectDelay(99), 15000);
  assert.match(html, /play\.textContent = 'Play'/);
  assert.match(html, /save\.textContent = 'Save'/);
  assert.match(html, /function playClip\(/);
  assert.match(html, /function saveClip\(/);
  assert.match(html, /\.playClip\(/);
  const main = fs.readFileSync(new URL('../android/app/src/main/java/com/you/life360monitor/MainActivity.kt', import.meta.url), 'utf8');
  const player = fs.readFileSync(new URL('../android/app/src/main/java/com/you/life360monitor/ClipPlayer.kt', import.meta.url), 'utf8');
  assert.match(main, /fun playClip\(/);
  assert.match(player, /TYPE_BUILTIN_SPEAKER/);
  assert.match(player, /setPreferredDevice/);
  assert.match(player, /AudioStateTrace\.log\("playback-end"/);
  assert.match(player, /route-restored/);
});

test('live stream reconnects in place and teardown closes the audio context', () => {
  const s = load();
  assert.equal(s.teardownReset().listening, false);
  assert.equal(s.teardownReset().playhead, 0);
  assert.match(html, /function attachWs\(/);
  assert.match(html, /function scheduleWsReconnect\(/);
  assert.match(html, /function teardownLive\(/);
  assert.match(html, /ac\.close\(\)/);
  assert.doesNotMatch(html, /location\.reload\(\)/);
  const engine = fs.readFileSync(new URL('../iphone/Engine.swift', import.meta.url), 'utf8');
  assert.match(engine, /SessionReleaseCore\.canReassert/);
  assert.match(engine, /releaseSessionForDisarm/);
});


test('record calls control persists locally and sends a real settings command', () => {
  const s = load();
  const saved = { callRec: true, mic: false };
  assert.equal(s.savedToggleValue(saved, 'callRec'), true);
  assert.equal(s.savedToggleValue(null, 'callRec'), false);
  assert.deepEqual(JSON.parse(JSON.stringify(s.toggleSettingMessage('callRec', true))), {
    type: 'settings', values: { callRec: true }
  });
  assert.deepEqual(JSON.parse(JSON.stringify(s.toggleSettingMessage('callRec', false))), {
    type: 'settings', values: { callRec: false }
  });
  assert.deepEqual(JSON.parse(JSON.stringify(s.mergeRemoteToggles({ callRec: true, mic: true }, { callRec: false }))),
    { callRec: false, mic: true });
  assert.match(html, /\['callRec','Record calls'\]/);
  assert.match(html, /lsSet\('l360\.toggles', cur\)/);
  assert.match(html, /send\(toggleSettingMessage\(p\[0\], i\.checked\)\)/);
  assert.match(html, /i\.checked = savedToggleValue\(savedVals, p\[0\]\)/);
  const settings = fs.readFileSync(new URL('../iphone/Settings.swift', import.meta.url), 'utf8');
  assert.match(settings, /FeatureStoreCore\.key\(k\.rawValue\)/);
  assert.match(settings, /FeatureStoreCore\.decode\(\s*store\.object\(forKey: FeatureStoreCore\.key\(k\.rawValue\)\),\s*defaultOn: k\.defaultOn\)/);
  assert.match(settings, /store\.set\(on, forKey: FeatureStoreCore\.key\(k\.rawValue\)\)/);
});

test('iPhone callRec is authoritative on dashboard load and server device sync', () => {
  const s = load();
  const storage = new Map([['l360.toggles', JSON.stringify({ callRec: false, mic: true })]]);
  const callRecInput = { dataset: { k: 'callRec' }, checked: false };
  const s2 = load({
    document: {
      getElementById() { return null; },
      querySelectorAll(sel) { return sel === '#toggles input' ? [callRecInput] : []; }
    },
    lsGet(k, d) { try { const v = storage.get(k); return v === undefined ? d : JSON.parse(v); } catch { return d; } },
    lsSet(k, v) { storage.set(k, JSON.stringify(v)); },
    window: {}
  });
  s2.applySettings({ type: 'settings', values: { callRec: true } });
  assert.equal(callRecInput.checked, true);
  assert.equal(JSON.parse(storage.get('l360.toggles')).callRec, true);
  assert.equal(s2.savedToggleValue(JSON.parse(storage.get('l360.toggles')), 'callRec'), true);
  s2.applySettings({ type: 'settings', values: { callRec: false } });
  assert.equal(callRecInput.checked, false);
  assert.equal(JSON.parse(storage.get('l360.toggles')).callRec, false);
  assert.equal(s2.savedToggleValue(JSON.parse(storage.get('l360.toggles')), 'callRec'), false);
  assert.equal(s.requestDeviceSettings().cmd, 'state');
  const settings = fs.readFileSync(new URL('../iphone/Settings.swift', import.meta.url), 'utf8');
  const relay = fs.readFileSync(new URL('../iphone/Relay.swift', import.meta.url), 'utf8');
  const server = fs.readFileSync(new URL('../server/server.js', import.meta.url), 'utf8');
  const android = fs.readFileSync(new URL('../android/app/src/main/java/com/you/life360monitor/RelayServer.kt', import.meta.url), 'utf8');
  assert.match(settings, /d\["sync"\] as\? Bool == true && key == "callRec"/);
  assert.match(settings, /publishSnapshot/);
  assert.match(relay, /Settings\.shared\.publishSnapshot\(\)/);
  assert.match(server, /type: 'settings', values: bools, \.\.\.scalars, sync: true/);
  assert.match(android, /put\("sync", true\)/);
});

test('mid-call record toggle wires start/finalize and OFF does not activate session', () => {
  const calls = fs.readFileSync(new URL('../iphone/Access.swift', import.meta.url), 'utf8');
  const engine = fs.readFileSync(new URL('../iphone/Engine.swift', import.meta.url), 'utf8');
  assert.match(calls, /func recordingSettingChanged\(\)/);
  assert.match(calls, /core\.setRecording\(/);
  assert.match(calls, /MicGate\.shared\.finishCallRecording\(session: tr\.session\)/);
  assert.match(engine, /func finishCallRecording\(session: String/);
  assert.match(engine, /releaseSessionForDisarm\(reassert: false\)/);
  assert.match(engine, /case \.callRec:\s*Calls\.shared\.recordingSettingChanged\(\)/);
  const applyBlock = engine.slice(engine.indexOf('private func apply(_ k: FeatureKey)'), engine.indexOf('extension MonitorEngine: AVCaptureVideoDataOutputSampleBufferDelegate'));
  const callRecCase = applyBlock.slice(applyBlock.indexOf('case .callRec:'), applyBlock.indexOf('case .clipCapture:'));
  assert.match(callRecCase, /Calls\.shared\.recordingSettingChanged\(\)/);
  assert.doesNotMatch(callRecCase, /setMic|startKeepAlive|startLive|startMic/);
});

test('alerts with missing or zero timestamps use receive time and shots honor device filter', () => {
  const s = load();
  const now = 1700000000000;
  assert.equal(s.alertTime(0, now), now);
  assert.equal(s.alertTime(undefined, now), now);
  assert.equal(s.alertTime(1234, now), 1234);
  const shots = [
    { t: 1, d: 'd1', b64: 'a' },
    { t: 2, d: 'd2', b64: 'b' },
    { t: 3, d: '', b64: 'c' }
  ];
  assert.deepEqual(Array.from(s.filterShots(shots, 'd1').map(x => x.b64)), ['a', 'c']);
  assert.deepEqual(Array.from(s.filterShots(shots, '*').map(x => x.b64)), ['a', 'b', 'c']);
  assert.equal(s.alertTime('', now), now);
  assert.equal(s.alertTime(-1, now), now);
  assert.notEqual(s.alertTime(0, now), 0);
});

test('keylog head append adds only new rows for 100 appended keys', () => {
  const s = load();
  const rows = Array.from({ length: 100 }, (_, i) => ({ t: 1000 + i, text: 'k' + i, key: 'k' + i }));
  const added = s.keylogNewHeadRows([], rows);
  assert.equal(added.length, 100);
  const next = s.keylogNewHeadRows(rows.map(r => r.key), [{ t: 2000, text: 'newest', key: 'newest' }, ...rows]);
  assert.deepEqual(Array.from(next.map(r => r.key)), ['newest']);
  assert.equal(s.keylogNewHeadRows(rows.map(r => r.key), rows).length, 0);
  const enc = load({ btoa: globalThis.btoa });
  assert.equal(enc.utf8Base64('héllo 😀'), Buffer.from('héllo 😀', 'utf8').toString('base64'));
});

test('loc frame updates where text and leaves error strip hidden', () => {
  const where = { textContent: '' };
  const err = { style: { display: 'none' }, textContent: '' };
  let shown = 0;
  const s = load({
    document: { getElementById(id) { return id === 'where' ? where : (id === 'errstrip' ? err : null); } },
    places: [],
    showErrorStrip() { shown += 1; }
  });
  const ok = s.safeHandle(function (m) { return s.handleLoc(m, 1700000005000); }, {
    type: 'loc', lat: 40.7128, lng: -74.006, dev: 'phone', t: 1700000000000, addr: 'New York'
  }, function () { shown += 1; });
  assert.equal(ok, true);
  assert.equal(shown, 0);
  assert.equal(err.style.display, 'none');
  assert.equal(where.textContent, 'phone: New York · 5s ago · current');
});

test('Locate button sends cmd locate, Refresh keeps dump, target checkbox controls dev', () => {
  assert.match(html, /id="locateBtn">Locate<\/button>/);
  assert.match(html, /id="locBtn">Refresh<\/button>/);
  const refreshBlock = html.slice(html.indexOf("getElementById('locBtn').onclick"), html.indexOf("if (document.getElementById('locateBtn'))"));
  assert.match(refreshBlock, /send\(\{ type: 'cmd', cmd: 'dump' \}\)/);
  const locateBlock = html.slice(html.indexOf("getElementById('locateBtn').onclick"), html.indexOf("document.getElementById('recentre')"));
  assert.match(locateBlock, /send\(\{ type: 'cmd', cmd: 'locate' \}\)/);
  assert.match(locateBlock, /setStatus\('locating'\)/);
  assert.match(locateBlock, /15000/);
  assert.match(locateBlock, /locateSpinner\(true\)/);
  assert.match(html, /#locateBtn\.spinning/);
  const sendSrc = html.slice(html.indexOf('function send(o)'), html.indexOf('function flushSendQueue()'));
  const runSend = (checked) => {
    const sent = [];
    const sandbox = {
      document: { getElementById(id) { return id === 'tgt' ? { checked } : null; } },
      state: { sel: 'phone-a' },
      ws: { readyState: 1, send(t) { sent.push(JSON.parse(t)); } },
      outq: [], outqDropped: 0, addLog() {}, setStatus() {}
    };
    vm.runInNewContext(sendSrc + '\nsend({ type: "cmd", cmd: "locate" });', sandbox);
    return sent[0];
  };
  const targeted = runSend(true);
  assert.equal(targeted.cmd, 'locate');
  assert.equal(targeted.dev, 'phone-a');
  const untargeted = runSend(false);
  assert.equal(untargeted.cmd, 'locate');
  assert.equal(Object.prototype.hasOwnProperty.call(untargeted, 'dev'), false);
});
