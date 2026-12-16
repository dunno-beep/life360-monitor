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

  assert.equal(s.ac.buffer.rate, 16000);
  assert.equal(s.ac.buffer.len, 3);
  assert.equal(s.ac.resumeCalls, 1);
  assert.equal(s.audioSeen, true);
  assert.equal(s.ac.sources.length, 1);

  const statuses = [];
  s.setStatus = (x) => statuses.push(x);
  s.ac = null;
  s.window.AudioContext = class extends FakeAC {
    resume() { return Promise.reject(new Error('not allowed')); }
  };
  s.playPcm(new Int16Array([1, 2]));
  await new Promise(r => setImmediate(r));
  assert.ok(statuses.at(-1).startsWith('Audio blocked - tap Audio ON:'), statuses.at(-1));

  s.ac = null;
  s.window.AudioContext = class extends FakeAC {
    createBuffer() { throw new Error('bad rate'); }
  };
  s.playPcm(new Int16Array([1, 2]));
  assert.equal(statuses.at(-1), 'Audio playback error: bad rate');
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
