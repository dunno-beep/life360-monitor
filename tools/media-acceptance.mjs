#!/usr/bin/env node
// Media acceptance CLI. Mock mode is a pre-check only; --target device is the
// release gate and uses the device harness GET /health + POST /run {case,seed}.
import fs from 'node:fs';
import { runMediaAcceptance, formatSummary, ACCEPTANCE_TOKEN } from './mock-agent.mjs';

function parseArgs(argv) {
  const out = { target: process.env.MEDIA_ACCEPTANCE_TARGET || 'mock',
    agentUrl: process.env.PAIRED_AGENT_URL || process.env.MEDIA_ACCEPTANCE_AGENT_URL || '',
    jsonOut: process.env.MEDIA_ACCEPTANCE_JSON || '',
    token: process.env.MEDIA_DEVICE_TOKEN || ACCEPTANCE_TOKEN,
    only: (process.env.MEDIA_ACCEPTANCE_CASES || '').split(',').map(s => s.trim()).filter(Boolean) };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--target') out.target = argv[++i];
    else if (a === '--mock') out.target = 'mock';
    else if (a === '--device') out.target = 'device';
    else if (a === '--agent-url') out.agentUrl = argv[++i];
    else if (a === '--token') out.token = argv[++i];
    else if (a === '--only') out.only = argv[++i].split(',').map(s => s.trim()).filter(Boolean);
    else if (a === '--json-out' || a === '--out') out.jsonOut = argv[++i];
    else if (a === '--help' || a === '-h') out.help = true;
    else { process.stderr.write(`unknown argument: ${a}\n`); process.exit(2); }
  }
  return out;
}

function assert(cond, msg) { if (!cond) throw new Error(msg); }

const DEVICE_CASES = [
  { name: 'jpeg200', seed: 101, expectStore: true },
  { name: 'kill_resume', seed: 102, expectStore: true },
  { name: 'corrupt_middle', seed: 103, expectStore: true, expectCorrupt: true, expectRetried: true },
  { name: 'drop_middle', seed: 104, expectStore: true, expectRetried: true },
  { name: 'duplicate_middle', seed: 105, expectStore: true, expectDuplicate: true },
  { name: 'external_5mb', seed: 106, expectStore: true },
  { name: 'relay_restart', seed: 107, expectStore: true },
  { name: 'wav30', seed: 108, expectStore: true },
  { name: 'capture_caps', seed: 109, expectStore: true },
  { name: 'over_ceiling', seed: 110, expectStore: false, expectReject: true },
  { name: 'out_of_order', seed: 111, expectStore: true },
  { name: 'final_corrupt', seed: 112, expectStore: true, expectCorrupt: true, expectRetried: true },
  { name: 'permanent_fail', seed: 113, expectStore: false, expectRetried: true },
  { name: 'heic_cap', seed: 114, expectStore: true, heic: true },
  { name: 'real_camera', seed: 115, expectStore: true, realCamera: true }
];

async function getHealth(base, token) {
  const res = await fetch(`${base}/health`, { headers: { Authorization: `Bearer ${token}` } });
  if (!res.ok) throw new Error(`health HTTP ${res.status}`);
  return res.json();
}

async function runDeviceSuite(args) {
  const base = args.agentUrl.replace(/\/$/, '');
  const h0 = await getHealth(base, args.token);
  for (const k of ['version', 'chunkMax', 'jpegCap', 'wavCap', 'blobsInFlight', 'retriesTotal', 'corruptionsTotal', 'storedBytes']) {
    assert(Object.prototype.hasOwnProperty.call(h0, k), `device /health missing server counter/key: ${k}`);
  }
  assert(h0.chunkMax === 262144, `device chunkMax=${h0.chunkMax}`);
  assert(h0.jpegCap === 204800, `device jpegCap=${h0.jpegCap}`);
  const cases = args.only.length ? DEVICE_CASES.filter(c => args.only.includes(c.name)) : DEVICE_CASES;
  if (!cases.length) throw new Error('no device cases selected');
  const results = [];
  for (let i = 0; i < cases.length; i++) {
    const c = cases[i];
    const started = process.hrtime.bigint();
    let result = null;
    let detail = '';
    let pass = false;
    let before = await getHealth(base, args.token);
    let after = before;
    try {
      const res = await fetch(`${base}/run`, {
        method: 'POST',
        headers: { Authorization: `Bearer ${args.token}`, 'Content-Type': 'application/json' },
        body: JSON.stringify({ case: c.name, seed: c.seed })
      });
      if (!res.ok) throw new Error(`run HTTP ${res.status}`);
      result = await res.json();
      after = await getHealth(base, args.token);
      assert(result.passed === true || result.ok === true, `${c.name} reported fail: ${result.detail || JSON.stringify(result)}`);
      assert(Number.isInteger(result.chunks), `${c.name} missing integer chunk count`);
      assert(Array.isArray(result.retried), `${c.name} missing retried indices`);
      // Server-side /health assertions: client green alone is never enough.
      assert(after.blobsInFlight === 0, `${c.name} server blobsInFlight=${after.blobsInFlight}`);
      assert(after.storedBytes >= before.storedBytes, `${c.name} server storedBytes regressed`);
      if (c.expectStore) assert(after.storedBytes > before.storedBytes, `${c.name} server storedBytes did not increase (silent drop?)`);
      else assert(after.storedBytes === before.storedBytes, `${c.name} unexpectedly stored bytes`);
      if (c.expectCorrupt) assert(after.corruptionsTotal > before.corruptionsTotal, `${c.name} server corruptionsTotal did not increase`);
      if (c.expectDuplicate) assert(after.retriesTotal > before.retriesTotal, `${c.name} server retriesTotal did not increase`);
      if (c.expectRetried) assert(result.retried.length > 0, `${c.name} missing retried indices`);
      if (c.heic) {
        assert(result.heic === true && result.jpeg === true, `${c.name} missing HEIC->JPEG re-encode flags`);
        assert(result.bytes <= 204800, `${c.name} JPEG bytes=${result.bytes} > 200KB`);
        assert(result.width > 0 && result.height > 0 && result.width <= 1600 && result.height <= 1600,
          `${c.name} JPEG dims=${result.width}x${result.height} exceed 1600px`);
      }
      pass = true;
      detail = `${result.detail || ''} | server storedBytes +${after.storedBytes - before.storedBytes}, corruptions +${after.corruptionsTotal - before.corruptionsTotal}, retries +${after.retriesTotal - before.retriesTotal}, inFlight ${after.blobsInFlight}`;
    } catch (e) {
      detail = e.message;
      pass = false;
    }
    const duration = Number(process.hrtime.bigint() - started) / 1e6;
    results.push({
      id: i + 1, title: `${c.name}${c.realCamera ? ' (real camera)' : ''}${c.heic ? ' (real HEIC -> capped JPEG)' : ''}`,
      status: pass ? 'PASS' : 'FAIL',
      chunks: result && Number.isInteger(result.chunks) ? result.chunks : '-',
      retries: result && Array.isArray(result.retried) ? result.retried.length : '-',
      duration_ms: Number(duration.toFixed(1)), detail,
      metrics: { case: c.name, seed: c.seed, retried: result && result.retried, health_before: before, health_after: after, result }
    });
  }
  const h1 = await getHealth(base, args.token);
  const passed = results.filter(x => x.status === 'PASS').length;
  return {
    target: 'device',
    cases: results,
    passed,
    failed: results.length - passed,
    total: results.length,
    seal_calls: 'server-tracked',
    blob_counters: ['server-tracked'],
    blob_counter_invariant: true,
    server_health: { initial: h0, final: h1 },
    duration_ms: 0
  };
}

const args = parseArgs(process.argv.slice(2));
if (args.help) {
  process.stdout.write(`usage: tests/media-acceptance.sh [--target mock|real-relay|device] [--agent-url URL] [--token TOKEN] [--only case1,case2] [--json-out FILE]\n`);
  process.exit(0);
}

let summary;
try {
  if (args.target === 'mock' || args.target === 'real-relay') {
    summary = await runMediaAcceptance({ target: args.target });
  } else if (args.target === 'device') {
    if (!args.agentUrl) {
      process.stderr.write('device target requires --agent-url URL or PAIRED_AGENT_URL (device harness GET /health + POST /run)\n');
      process.exit(2);
    }
    summary = await runDeviceSuite(args);
  } else {
    process.stderr.write(`unknown target: ${args.target}\n`);
    process.exit(2);
  }
} catch (e) {
  process.stderr.write(`media acceptance error: ${e.message}\n`);
  process.exit(2);
}

if (args.jsonOut) {
  fs.mkdirSync(new URL('.', `file://${args.jsonOut}`).pathname, { recursive: true });
  fs.writeFileSync(args.jsonOut, JSON.stringify(summary, null, 2));
}
process.stdout.write(formatSummary(summary) + '\n');
process.exit(summary.failed ? 1 : 0);
