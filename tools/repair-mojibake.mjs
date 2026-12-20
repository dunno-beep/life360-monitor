#!/usr/bin/env node
// Best-effort one-off repair for already-stored mojibake in keylog rows.
// Usage: node tools/repair-mojibake.mjs [--apply] [--file path]
import fs from 'node:fs';
import path from 'node:path';
import { fileURLToPath } from 'node:url';

const args = process.argv.slice(2);
const apply = args.includes('--apply');
const fileArgIdx = args.indexOf('--file');
const file = fileArgIdx >= 0 && args[fileArgIdx + 1]
  ? args[fileArgIdx + 1]
  : args.find(a => !a.startsWith('--')) || '';

export const badCount = (s) => (String(s).match(/\uFFFD/g) || []).length;
export function repair(text) {
  if (typeof text !== 'string') return { text, changed: false };
  const bytes = Buffer.from(text, 'latin1');
  const candidate = bytes.toString('utf8');
  const valid = Buffer.from(candidate, 'utf8').toString('utf8') === candidate;
  const fffdDrops = badCount(candidate) < badCount(text);
  const losslessLatin1 = bytes.toString('latin1') === text;
  return valid && candidate !== text && (fffdDrops || losslessLatin1)
    ? { text: candidate, changed: true }
    : { text, changed: false };
}
const isMain = process.argv[1] && path.resolve(process.argv[1]) === fileURLToPath(import.meta.url);
if (!isMain) {
  // imported by tests
} else {

let raw;
if (file) {
  try { raw = fs.readFileSync(file, 'utf8'); }
  catch (e) { console.error(`Cannot read JSON file ${file}: ${e.message}`); process.exit(1); }
} else if (!process.stdin.isTTY) {
  if (apply) { console.error('--apply requires --file <path>; stdin is read-only'); process.exit(1); }
  raw = fs.readFileSync(0, 'utf8');
} else {
  console.error('Usage: node tools/repair-mojibake.mjs [--apply] --file <path>  (or pipe JSON on stdin)');
  process.exit(1);
}
let data;
try { data = JSON.parse(raw); }
catch (e) { console.error(`Invalid JSON: ${e.message}`); process.exit(1); }

let rowCount = 0;
let changed = 0;
const samples = [];
function visitString(s, setter) {
  rowCount++;
  const r = repair(s);
  if (r.changed) {
    changed++;
    if (samples.length < 5) samples.push({ before: s, after: r.text });
    setter(r.text);
  }
}
function visitArray(arr) {
  if (!Array.isArray(arr)) return;
  for (let i = 0; i < arr.length; i++) {
    const v = arr[i];
    if (typeof v === 'string') visitString(v, (nv) => { arr[i] = nv; });
    else if (v && typeof v === 'object' && typeof v.text === 'string') visitString(v.text, (nv) => { v.text = nv; });
  }
}
if (Array.isArray(data)) {
  visitArray(data);
} else if (data && typeof data === 'object') {
  if (Array.isArray(data.keys)) visitArray(data.keys);
  if (Array.isArray(data.keylog)) visitArray(data.keylog);
  if (Array.isArray(data.log)) visitArray(data.log);
}

console.log(JSON.stringify({
  mode: apply ? 'apply' : 'dry-run',
  file: file || '<stdin>',
  rows: rowCount,
  changed,
  samples
}, null, 2));

if (apply && changed > 0) {
  const tmp = `${file}.tmp-${process.pid}`;
  fs.writeFileSync(tmp, JSON.stringify(data, null, 2) + '\n');
  fs.renameSync(tmp, file);
  console.log(`Applied ${changed} repaired keylog row(s) to ${file}`);
} else if (!apply) {
  console.log('Dry run only; pass --apply to write changes.');
}
}
