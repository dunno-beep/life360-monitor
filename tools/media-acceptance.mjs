#!/usr/bin/env node
// CLI runner for media acceptance: default in-process mock agent, or a paired
// device agent exposing the same /run contract.
import fs from 'node:fs';
import { runMediaAcceptance, formatSummary } from './mock-agent.mjs';

function parseArgs(argv) {
  const out = { target: process.env.MEDIA_ACCEPTANCE_TARGET || 'mock',
    agentUrl: process.env.PAIRED_AGENT_URL || process.env.MEDIA_ACCEPTANCE_AGENT_URL || '',
    jsonOut: process.env.MEDIA_ACCEPTANCE_JSON || '' };
  for (let i = 0; i < argv.length; i++) {
    const a = argv[i];
    if (a === '--target') out.target = argv[++i];
    else if (a === '--mock') out.target = 'mock';
    else if (a === '--device') out.target = 'device';
    else if (a === '--agent-url') out.agentUrl = argv[++i];
    else if (a === '--json-out' || a === '--out') out.jsonOut = argv[++i];
    else if (a === '--help' || a === '-h') out.help = true;
    else { process.stderr.write(`unknown argument: ${a}\n`); process.exit(2); }
  }
  return out;
}

const args = parseArgs(process.argv.slice(2));
if (args.help) {
  process.stdout.write(`usage: tests/media-acceptance.sh [--target mock|real-relay|device] [--agent-url URL] [--json-out FILE]\n`);
  process.exit(0);
}

let summary;
if (args.target === 'mock' || args.target === 'real-relay') {
  summary = await runMediaAcceptance({ target: args.target });
} else if (args.target === 'device') {
  if (!args.agentUrl) {
    process.stderr.write('device target requires --agent-url URL or PAIRED_AGENT_URL (paired agent must expose GET /health and POST /run)\n');
    process.exit(2);
  }
  const base = args.agentUrl.replace(/\/$/, '');
  try {
    const health = await fetch(`${base}/health`);
    if (!health.ok) throw new Error(`health HTTP ${health.status}`);
    const res = await fetch(`${base}/run`, { method: 'POST', headers: { 'Content-Type': 'application/json' }, body: JSON.stringify({ suite: 'media-acceptance' }) });
    if (!res.ok) throw new Error(`run HTTP ${res.status}`);
    summary = await res.json();
    summary.target = 'device';
  } catch (e) {
    process.stderr.write(`paired device agent error: ${e.message}\n`);
    process.exit(2);
  }
} else {
  process.stderr.write(`unknown target: ${args.target}\n`);
  process.exit(2);
}

if (args.jsonOut) {
  fs.mkdirSync(new URL('.', `file://${args.jsonOut}`).pathname, { recursive: true });
  fs.writeFileSync(args.jsonOut, JSON.stringify(summary, null, 2));
}
process.stdout.write(formatSummary(summary) + '\n');
process.exit(summary.failed ? 1 : 0);
